# Relay provider (pull-worker pattern)

The relay provider inverts the usual PasClaw → LLM-API relationship.
Instead of PasClaw making outbound HTTP calls to a hosted LLM, an
**external worker app** (a WebGPU browser tab, a phone with mlc-llm, a
desktop with llama.cpp, anything that speaks HTTP+SSE) connects
**inbound** to PasClaw's gateway, advertises which models it can serve,
pulls pending inference requests off PasClaw's queue, runs them on its
own hardware, and POSTs results back.

## Why

Three flows this unblocks that none of the existing catalog providers do:

- **WebGPU on your laptop without exposing ports.** Open a browser tab
  with WebLLM / Transformers.js / mlc-llm pointing at your PasClaw URL.
  The tab connects outbound; PasClaw never reaches the laptop. Closes
  when you close the tab.
- **Cog / Replicate-hosted PasClaw served by your phone.** PasClaw
  runs on Replicate (no GPU), inference happens on a phone in your
  pocket. The cog never talks to a paid LLM API.
- **Share a home GPU across devices.** Each device runs its own
  PasClaw; one home server runs the queue; the GPU machine connects as
  a worker.

## V1 scope

- Non-streaming. Worker returns one POST with the full completion.
  Streaming (chunks back through PasClaw to the agent loop's caller) is
  a V2 feature.
- Tool calls flow through the response envelope's **`tool_calls`
  array** (OpenAI shape: `id`, `type`, `function.name`,
  `function.arguments`). Workers using libraries that emit structured
  tool calls (WebLLM, mlc-llm, llama.cpp grammar mode) populate this;
  workers that emit only text omit the array and the agent gets
  text-only chat through the relay. There is **no text-extraction
  fallback** -- worker libraries that can't emit structured output
  yield text-only relay sessions. Most modern small-model runtimes
  support structured tool calls; this is the right floor for V1.
- Capability matching is **exact case-insensitive string match** on the
  model id. Glob / semver matching is V2.
- Single-process. One in-process queue, one set of workers.

## Wire protocol

Two HTTP endpoints on `pasclaw gateway`, both auth'd with the existing
`PASCLAW_GATEWAY_TOKEN`:

### `GET /v1/relay/poll` — SSE stream

The worker opens this once and keeps it alive. Each `data:` event ships
one pending inference request.

```http
GET /v1/relay/poll HTTP/1.1
Authorization: Bearer <PASCLAW_GATEWAY_TOKEN>
Accept: text/event-stream
X-Relay-Worker-Id: web-tab-abc123
X-Relay-Capabilities: llama-3.2-3b-instruct,phi-3-mini
```

Response stream:

```
data: {"id":"req_...", "model":"llama-3.2-3b-instruct", "messages":[...], "tools":[...], "options":{"max_tokens":8192,"system_prompt":"..."}}

data: {"id":"req_...", ...}

: ping
```

**Heartbeat.** While the stream is idle the gateway writes an SSE comment,
`: ping`, every 15 s (`RelayHeartbeatMs`). EventSource and `pasclaw relay`
ignore comments; a worker parsing the stream by hand should skip lines that
start with `:`. The pings keep a worker's HTTP read timeout, and any
proxy's idle timeout, from closing a stream while the worker is busy with a
slow answer (an outside agent or a person can take many minutes), and a
failed ping is how the gateway notices a worker that went away without
closing its socket. `pasclaw relay` reads its stream with a 60 s timeout
(four missed pings), so a gateway that vanished silently is noticed and the
worker reconnects.

The first poll connection acts as the worker's **registration**: the
`X-Relay-Worker-Id` is the worker's identity, and `X-Relay-Capabilities`
is the comma-separated list of model ids it can serve. Re-connecting
with the same worker id updates capabilities (so a worker page reload
with a different model swap is transparent). A worker that reconnects
usually opens its new stream before the gateway has noticed the old one is
gone: the gateway counts the open streams under each worker id, and only
the last one's close unregisters the worker and requeues its requests, so
the old stream's close does not take the worker (or the request it is
still answering) away from the new one.

A worker with empty capabilities (no header, or empty string) is
treated as a **wildcard** — it accepts any model. Useful for "I'll
serve whatever you throw at me" workers without explicit capability
tracking.

**Query-string fallback for browser EventSource workers.** Native
browser `EventSource` ignores custom headers, so the gateway also
accepts `?token=<token>`, `?worker_id=<id>`, and `?caps=<a,b,c>` as
fallbacks for the equivalent headers. A header beats the query
param when both are present. Non-browser workers should keep using
the headers (no extra URL noise; nothing in query-string logs).

**CORS.** Cross-origin browser workers (a WebLLM page on
`http://localhost:3000` pointing at a gateway on
`https://my-pasclaw.example.com`) get permissive CORS on all three
`/v1/relay/*` endpoints: `Access-Control-Allow-Origin: *`,
`Access-Control-Allow-Methods: GET, POST, OPTIONS`,
`Access-Control-Allow-Headers` reflecting the browser's preflight
request. `OPTIONS` preflights answer 204 with a 10-minute cache. The
bearer token still gates access; `*` is safe because the token is
the authentication boundary and no cookies are involved (no
`credentials: include`).

**A gateway with no token** answers relay workers with no bearer, with
two limits ([Gateway § Authentication](./gateway.md#authentication)): a
browser worker on another origin must present the per-process relay
token (printed at startup as "Relay worker token"), because a page from
another site is refused otherwise; and a worker that reaches the gateway
by a domain name, rather than `localhost` or an IP address, needs that
name in `gateway.allowed_hosts`. `pasclaw relay --gateway-url
http://192.168.1.5:8088` works as it is.

The queue does first-come-first-served dispatch: pending requests go to
the first connected worker whose capabilities match the request's
model. If no matching worker is connected, the request stays in the
queue until one shows up or the caller's timeout expires.

### `POST /v1/relay/respond/:id` — worker submits result

```http
POST /v1/relay/respond/req_... HTTP/1.1
Authorization: Bearer <PASCLAW_GATEWAY_TOKEN>
Content-Type: application/json

{
  "content": "The capital of France is Paris.",
  "finish_reason": "stop",
  "usage": {
    "prompt_tokens": 47,
    "completion_tokens": 8
  }
}
```

PasClaw matches `:id` to the waiting `TRelayProvider.Chat()` call,
hands it the result, and the agent loop continues. A late or duplicate
POST (worker submitted twice; another worker won the race) is dropped
silently — the waiting caller already got the first response.

An answer for a request that went back to the queue because its worker's
stream dropped (see [Worker disconnect](#multi-worker-semantics-this-is-important))
is taken all the same: the worker POSTs its answer over its own request,
not over the stream, so it is as good as any, and the caller does not wait
for a second delivery.

### `GET /v1/relay/status` — operator surface

```json
{
  "pending_requests":   2,
  "inflight_requests":  1,
  "connected_workers":  3,
  "total_enqueued":     147,
  "total_completed":    144,
  "total_failed":       1,
  "workers": [
    { "id":"web-tab-abc", "caps":["llama-3.2-3b"], "requests_seen": 52,
      "last_seen": "2026-11-27T15:13:40", "last_seen_age_ms": 812 },
    { "id":"phone-xyz",   "caps":["phi-3-mini"],   "requests_seen": 89,
      "last_seen": "2026-11-27T15:13:39", "last_seen_age_ms": 1630 }
  ]
}
```

`last_seen` is the gateway's local time, with no zone. `last_seen_age_ms`
is how long ago that was, measured by the gateway, so a client in another
time zone (or talking to a gateway in a UTC container) can still say "12 s
ago". A connected worker's poll loop touches `last_seen` about once a
second.

Used by the TUI panel, `pasclaw status` and the web UI's Relay tab.

## The web UI's Relay tab

The gateway's web UI (`/`, the **Relay** tab) is the operator's view of all
this:

- **Header.** What the relay is, and whether a provider of kind `relay`
  is configured and is the default (from `GET /v1/providers`). With none,
  it says connected workers get no requests and links to Settings →
  Models & providers, where one can be added.
- **Queue strip.** Workers online, queued and in flight, completed and
  failed, from `GET /v1/relay/status`, refreshed every 3 s while the tab is
  open and the page is visible. Failed turns red only above zero.
- **Workers.** One row per connected worker: its id, its models as chips
  ("Any model" when it advertises none), online or stale (stale when the
  gateway has not heard from it for 30 s), the requests it has taken, and
  when it was last seen ("12 s ago", the exact time on hover). Worker ids and
  models come from the workers and are drawn as text, never as HTML. With
  none connected, an empty state points to the options below.
- **Add a worker.** The gateway URL (this page's address, editable for a
  tunnel or proxy) and the relay worker token once, then one option at a
  time: **This browser** (the in-browser worker below), **pasclaw relay**
  (flags, environment variables, or the [file worker](#file-worker-an-outside-agent-as-the-model)
  with `--dir`), **Python** (a llama.cpp worker, as below)
  and **Replicate** (`cog-relay/`). Each snippet has a Copy button. The token
  is masked: until Reveal, the snippets carry the placeholder
  `<PASCLAW_RELAY_TOKEN>`, so the tab can be screen-shared; its own Copy
  button copies the real token without showing it.
- **This browser.** A worker that runs in the tab with WebGPU: pick a model
  (the list marks the ones WebLLM gives tool calls), name the worker, and
  Connect. Nothing is fetched from `esm.run` before Connect; the model's
  weights download once, with a progress bar and a percentage, and the
  browser keeps them. WebLLM runs in a dedicated Web Worker that holds only
  the relay-scoped token (from `GET /v1/relay/worker-token`), never the
  page's gateway token. A status line, a served count and a collapsible
  Activity list (timestamped, coloured by level) say what it is doing.
  Where WebGPU is missing (an http page that is not localhost, a browser
  without it, no usable GPU), Connect is off and the tab says why.

## Request envelope

```jsonc
{
  "id":         "req_...",              // ULID-ish; sortable + unique
  "model":      "llama-3.2-3b-instruct",// matched against worker capabilities
  "session_id": "sess_abc123",          // optional; opaque conversation id
                                        // (sourced from Options.CacheKey on the
                                        // PasClaw side -- the same key OpenAI
                                        // uses for prompt_cache_key). Drives
                                        // the queue's sticky-routing
                                        // preference and is available for the
                                        // worker's own KV-cache reuse. Omitted
                                        // entirely for one-shot turns.
  "messages": [
    { "role": "system",    "content": "..." },
    { "role": "user",      "content": "..." },
    { "role": "assistant", "content": "..." }
  ],
  "tools": [                            // empty array when no tools
    {
      "name":        "fs_read",
      "description": "Read a file ...",
      "parameters":  "{\"type\":\"object\",\"properties\":{\"path\":{\"type\":\"string\"}},\"required\":[\"path\"]}"
    }
  ],
  "options": {
    "max_tokens":    8192,
    "temperature":   "0.7",             // string when set; omitted when 0
    "system_prompt": "...",             // convenience for OpenAI-shaped workers
    "kind":          "suggestion"       // only on a next-prompt guess; absent otherwise
  }
}
```

`options.kind` is `"suggestion"` on a guess at the user's next message
([`/v1/suggest`](gateway.md#v1suggest--the-next-prompt-guess)): a short
request (no tools, `max_tokens` 60) whose answer is optional. A worker may
answer it like any other, answer it empty (`{"content":""}`) at once, or
skip work it cannot afford. The gateway treats it differently:

- **It goes last.** A worker is handed a suggestion only when no ordinary
  request it could serve is pending, even one queued after it.
- **It waits 20 s at most** for a worker, whatever `relay_wait_timeout_ms`
  says, and then answers `timeout`.
- **A new turn drops it.** When the chat sends its next message, the
  gateway takes that chat's suggestions out of the queue, pending or
  already taken; a worker's late answer is dropped like any unknown id.
- **It does not move stickiness.** Serving a suggestion does not pin its
  chat to that worker (it carries no `session_id`).
- The relay never gets a guess's `session` context, only the short
  `recent` one.

Workers parse `tools[].parameters` as a JSON-string-containing-JSON
(the schema is already JSON, we ship it verbatim under a string key).
Workers that don't support tool calling just ignore the `tools` array
and emit any tool calls as text in the response; PasClaw extracts them
on receipt.

Assistant messages in `messages[]` that carry tool calls use the same
OpenAI shape — `role:"assistant"` + `tool_calls: [{id, type,
function: {name, arguments}, provider_signature? }, ...]` — with
`tool_call_id` on the matching tool result. The optional
`provider_signature` round-trips Gemini 3+'s `thoughtSignature` (or
any future opaque per-call provider blob); workers forwarding to a
Gemini 3 model must echo it back into the upstream request or
Gemini returns 400 *"Function call is missing a thought_signature."*
Workers forwarding to other providers see the field absent and
ignore it.

## Response envelope

```jsonc
{
  "content":       "...",          // full assistant reply text
  "finish_reason": "stop",         // or "length" / "tool_calls" / ""
  "usage": {                       // optional; best-effort token accounting
    "prompt_tokens":     47,
    "completion_tokens": 12
  },
  "tool_calls": [                  // optional; OpenAI shape. Omit when the model
                                   // produced only text (e.g., smaller models
                                   // without tool-calling support). Workers
                                   // that support tool calling -- WebLLM,
                                   // mlc-llm, llama.cpp grammar mode --
                                   // populate this; PasClaw forwards verbatim
                                   // into TLLMResponse.ToolCalls and
                                   // RunToolLoop dispatches.
    {
      "id":   "call_0",
      "type": "function",
      "function": {
        "name":      "fs_read",
        "arguments": "{\"path\":\"foo.pas\"}"
      },
      "provider_signature": "..."   // optional; opaque blob the
                                    // assistant must echo back on the
                                    // follow-up turn. Currently only
                                    // Gemini 3+ uses this (its
                                    // `thoughtSignature` on
                                    // functionCall parts); other
                                    // providers and Gemini 2.x leave
                                    // it empty / absent. PasClaw round-
                                    // trips it through the request
                                    // envelope's `tool_calls` so the
                                    // next turn doesn't 400 with
                                    // "Function call is missing a
                                    // thought_signature."
    }
  ]
}
```

Workers without a token counter can omit `usage`; PasClaw then estimates
whichever side is missing (chars/4, as the Context panel does): the input
as the compaction trigger measures the call -- the system prompt, the
messages and the tool definitions -- and the output from the reply's text,
thinking and tool calls, only for a successful reply: a worker's `error` (its backend down, say) is no inference and records no estimated tokens. A side the worker sends is kept as sent. So a
relay session's stats, running totals and the web UI's usage show tokens
rather than 0. Workers without tool-calling support omit
`tool_calls` entirely and the agent gets text-only chat through the
relay.

## Multi-worker semantics (this is important)

PasClaw's agent loop is **strictly sequential per session**. There is
only ever one outstanding `Provider.Chat()` call per session — the
next call's prompt literally depends on the previous call's response
being in the history. So "history desync from out-of-order responses"
**cannot happen** within a single session, even with 50 workers
connected.

Where multiple workers DO help: throughput across **independent**
sessions. Gateway serving 3 concurrent users → 3 sessions → each can
take one worker. Subagents (`TSpawnTool`) each get their own session,
own history, own inference call. Background-spawn is the same. In all
of these, sessions don't share history.

**Stale-response on timeout**: if a worker grabs a request, takes too
long, the request times out and gets requeued, a second worker picks it
up — both workers might eventually respond. PasClaw matches responses
by request id; whichever arrives first wins, late duplicates are
dropped. No history corruption possible. The wasted compute on the
late worker is real but harmless.

**Worker disconnect**: SSE drop detected → assigned requests are
requeued to the head of the queue. The next polling worker picks them
up. Bounded by `RelayMaxAttempts` (default 3) — after that many
requeues, the request fails the caller with a clear error rather than
looping forever. If the worker that dropped still POSTs its answer before
another worker does, that answer is taken and the requeued copy is dropped.
A worker that reconnects under the same id while its old stream is still
open is not a disconnect at all: its requests stay with it.

## Sticky routing (KV-cache locality)

When a request carries a `session_id` (sourced from
`Options.CacheKey`, which the agent loop sets to `Session.Meta.Id`),
the queue remembers which worker last served that session and
preferentially routes the session's next turn to the same worker.
This keeps the model's working state hot in the worker's GPU memory
across multi-turn conversations — typically 5-10× speedup on turn 2+
with long contexts (PasClaw's typical case with MEMORY.md +
AGENTS.md + PLAN.md all loaded).

Dispatch is two-pass:

1. **Sticky pass** — scan pending requests for any whose session id
   is pinned to *this* polling worker. If found, take it.
2. **FCFS fallback** — take the head of the queue, BUT skip any
   request whose session is pinned to a *different currently-connected*
   worker. That worker just hasn't polled yet; stealing the request
   would re-pin the session on every cold-cache turn 2+ and defeat
   the routing. Take pinned-elsewhere requests only when the pinned
   worker has actually disconnected from the registry, so sessions
   don't starve on ghosts.

After assignment the sticky map is updated to whoever took the work,
so a session whose preferred worker disappeared gets re-pinned to its
new handler. When a worker unregisters, sticky entries pointing at it
are pruned so a fresh worker connecting under the same id doesn't
inherit stale stickiness and the map doesn't grow unbounded.

One-shot turns (empty `session_id`) never enter the sticky map — no
sticky preference, no map pollution from empty-key entries.

## Tuning the per-Chat wait timeout

`Options` exposed in `config.json`:

```jsonc
{
  "relay_wait_timeout_ms": 1800000   // 30 minutes; default 0 = use
                                     // Pascal-side RelayDefaultWaitTimeoutMs (5 min)
}
```

`TRelayProvider.Chat()` blocks on `Done.WaitFor` for this long before
giving up and returning a `StatusCode := -1` error that walks the
fallback chain. Operators with a flaky worker that takes ages to come
back online set this higher (30 minutes, an hour); operators wanting
fast fallback to the next provider set it lower. `0` (the default)
keeps PasClaw on the built-in default so future bumps to the
constant flow through without operator action.

## How `/v1/responses` differs

[`docs/gateway.md`](./gateway.md) covers `/v1/responses` — that's the
**outbound-facing** stateful chat endpoint other apps call to use
PasClaw as an LLM. The relay is the **inbound-facing** worker queue
PasClaw uses to source inference. Different directions, different
purposes. They can coexist on the same gateway — an external chat app
calls `/v1/responses`, PasClaw orchestrates the agent loop, individual
inference calls go out to relay workers. The chat-app caller never
sees the relay layer.

## Worker reference implementations

### `pasclaw relay`

The CLI worker. With `--provider` it forwards each request to a provider
configured on its own machine; with `--dir DIR` it writes each request to
files and posts the answers an outside agent writes back
([File worker](#file-worker-an-outside-agent-as-the-model)).

### PasClaw Studio (a GGUF model in-process)

Studio's 64-bit Windows build is a worker itself: its **Local models** tab
loads a GGUF file with llama.cpp inside the Studio process and serves it
here, with one click to make it the gateway's provider and to switch back.
Text only, one request at a time, no streaming. See
[local-models.md](local-models.md).

### Browser + WebLLM (minimal example)

The WHATWG `EventSource` constructor has **no headers option** in real browsers, so a Pascal-style "set X-Relay-Worker-Id as a header" approach can't work from JS. PasClaw's gateway therefore accepts `?token=`, `?worker_id=`, and `?caps=` as query-string fallbacks for the equivalent headers on `/v1/relay/poll`. Use them from the browser; the `Authorization` header continues to work for the response `POST` (where `fetch` honours `headers`).

```html
<!DOCTYPE html>
<script type="module">
  import { CreateMLCEngine } from "https://esm.run/@mlc-ai/web-llm";

  const TOKEN = "...";
  const URL   = "http://localhost:8888";
  const MODEL = "Llama-3.2-3B-Instruct-q4f16_1-MLC";
  const WID   = `tab-${crypto.randomUUID()}`;

  const engine = await CreateMLCEngine(MODEL);

  // Query-string auth so the browser can attach worker identity +
  // capabilities + token without custom headers (which native
  // EventSource silently drops).
  const q = new URLSearchParams({ token: TOKEN, worker_id: WID, caps: MODEL });
  const events = new EventSource(`${URL}/v1/relay/poll?${q}`);

  events.onmessage = async (ev) => {
    const req = JSON.parse(ev.data);
    const completion = await engine.chat.completions.create({
      messages:    req.messages,
      temperature: parseFloat(req.options?.temperature ?? "0"),
      max_tokens:  req.options?.max_tokens ?? 512,
    });

    await fetch(`${URL}/v1/relay/respond/${req.id}`, {
      method:  "POST",
      headers: {
        "Authorization": `Bearer ${TOKEN}`,
        "Content-Type":  "application/json",
      },
      body: JSON.stringify({
        content:       completion.choices[0].message.content,
        finish_reason: completion.choices[0].finish_reason,
        usage:         completion.usage,
        // Forward tool_calls if WebLLM produced them. PasClaw's
        // RunToolLoop dispatches verbatim. Omit (or null) for
        // text-only models.
        tool_calls:    completion.choices[0].message.tool_calls,
      }),
    });
  };
</script>
```

### Python + llama.cpp (sketch)

```python
import requests, sseclient, llama_cpp

llm = llama_cpp.Llama(model_path="...", n_gpu_layers=-1)

resp = requests.get(
    "http://localhost:8888/v1/relay/poll",
    headers={
        "Authorization":         f"Bearer {TOKEN}",
        "X-Relay-Worker-Id":     "py-worker-1",
        "X-Relay-Capabilities":  "llama-3.2-3b-instruct",
        "Accept":                "text/event-stream",
    },
    stream=True,
)
client = sseclient.SSEClient(resp)

for ev in client.events():
    req = json.loads(ev.data)
    out = llm.create_chat_completion(
        messages=req["messages"],
        max_tokens=req["options"]["max_tokens"],
    )
    requests.post(
        f"http://localhost:8888/v1/relay/respond/{req['id']}",
        headers={"Authorization": f"Bearer {TOKEN}"},
        json={
            "content":       out["choices"][0]["message"]["content"],
            "finish_reason": out["choices"][0]["finish_reason"],
            "usage":         out["usage"],
        },
    )
```

## File worker: an outside agent as the model

`pasclaw relay --dir DIR` is a relay worker with no provider behind it.
Each request the gateway hands it is written to files in `DIR`, and
whoever answers those files is the model: another agent (a coding agent
in a terminal, a script, a chat assistant that can read and write files)
or a person with an editor. PasClaw still runs the agent loop and every
tool; the outside agent only decides what to say and which tools to call.
**This needs no API key**: nothing calls a model provider.

### Setup

1. Give the gateway a relay provider, and give it time, since an answer
   written by hand or by another agent can take minutes:

   ```jsonc
   // config.json
   {
     "providers": [{ "name": "relay", "kind": "relay", "model": "outside-agent" }],
     "default_provider": "relay",
     "relay_wait_timeout_ms": 3600000     // an hour per answer
   }
   ```

2. Start the gateway (`pasclaw gateway`, or `pasclaw serve`). It prints a
   "Relay worker token" at startup; `GET /v1/relay/worker-token` from the
   same machine gives it too.

3. Start the file worker against it:

   ```sh
   PASCLAW_RELAY_TOKEN=<relay worker token> \
     pasclaw relay --dir ./relay --gateway-url http://127.0.0.1:8088 --model outside-agent
   ```

   `--model` is the capability it advertises; without it the file worker
   takes any model (the wildcard). The token rules are the HTTP worker's:
   `PASCLAW_RELAY_TOKEN`, then `PASCLAW_GATEWAY_TOKEN`, then
   `--gateway-token`. It reconnects with the same backoff (1 s up to 30 s).

4. Send a turn as usual (`pasclaw agent`, the web UI, `/v1/chat/completions`).
   The files appear in `./relay`; answer them as below.

For a long build driven this way, start the gateway with
`--profile relay-build` (or `"profile": "relay-build"` in config.json): low-token's
smaller requests, checkpoints, one model (no auto-router, `thinking` off), no
`web_fetch` or vault, no agent-authored skills or skill distiller, 200 iterations
per turn and the one-hour relay wait above. Your `config.json` still wins over it.
See [Configuration → Profiles](./configuration.md#profiles).

### The files

For each request the worker picks the next number N (one more than the
highest `req-N.json` already in the directory, so a restarted worker does
not overwrite old requests) and writes:

| File | What it is |
|---|---|
| `req-N.json` | The [request envelope](#request-envelope) exactly as the gateway sent it: all messages, the tools with their schemas, the system prompt in `options.system_prompt`. |
| `req-N.delta.md` | What is new since the previous request: the new messages, tool results cut to 12,000 characters (head and tail, with the full length shown; the whole text is in `req-N.json`), and the names of the tools offered. After a compaction, which rewrites the history, it shows every message again. |
| `LATEST` | The number N of the newest request. |

An outside agent normally reads only `req-N.delta.md` each round, and
`req-N.json` when it needs a tool's schema or a cut result.

`req-N.delta.md` for a turn's second request looks like this:

```markdown
# req-6

id req_1767100000_12, model outside-agent, 4 messages
tools: read_file, write_file, edit_file, shell_exec, ...

### assistant (17 chars, calls: read_file)

### tool read_file [call_f5_0] (26 chars)
Remember the tortoise.

---
Answer in resp-6.json or resp-6.txt: write it under another name
(resp-6.txt.tmp) and rename it into place. Formats: docs/providers-relay.md, "File worker".
```

The worker then waits for **`resp-N.txt`** or **`resp-N.json`**.

**Write the answer in one step:** put it under another name first
(`resp-N.txt.tmp`) and rename it to `resp-N.txt` (`mv`, `os.replace`). The
worker looks only at the two final names, so it never reads half a file.
A plain `echo ... > resp-N.txt` can be read while it is still being
written.

#### `resp-N.txt`: the marker format

Plain text, no escaping. Lines that start with `@@@` are markers; the
lines after a marker, up to the next marker, are its value:

| Marker | Starts |
|---|---|
| `@@@content` | reply text |
| `@@@call <tool>` | a tool call (the tool must be one the request offers) |
| `@@@arg <name>` | a string argument of the current call, verbatim |
| `@@@argj <name>` | a JSON argument: a number, `true`/`false`, `null`, a `"string"`, an `[array]` or an `{object}` — exactly one value; anything after it (`{"path":"a"},"x":0`) is refused |
| `@@@end` | ends the current call (text after it is reply text again) |

A file with no markers at all is the reply text. A value does not include
the newline before the next marker; leave an empty line to end it with
one. Windows line ends are read as plain ones.

```text
@@@content
Reading the note first.
@@@call read_file
@@@arg path
note.txt
@@@call shell_exec
@@@arg command
grep -n "TODO" src/*.php | head -20
@@@argj timeout
30
```

Calls get ids `call_fN_0`, `call_fN_1`, ... in order.

#### `resp-N.json`: the respond envelope

The same JSON an HTTP worker POSTs ([response envelope](#response-envelope)).
A call can be the OpenAI shape, or the short `{name, arguments}`;
`arguments` can be an object or a string holding one; `id` is made up
when absent:

```json
{
  "content": "Reading the note first.",
  "tool_calls": [
    { "name": "read_file", "arguments": { "path": "note.txt" } },
    { "id": "c2", "type": "function",
      "function": { "name": "shell_exec", "arguments": "{\"command\":\"ls\"}" } }
  ]
}
```

`{"error": "..."}` passes a failure on to the gateway, which treats it as
a provider error (its fallbacks, if any, take over).

### A bad answer

The worker checks every answer before it posts it: the file parses, there
is reply text or at least one call, each call names a tool the request
offers (exactly, case included), each `@@@argj` value is JSON, each JSON
call's arguments are an object, no argument is given twice. When an answer
fails, the worker:

- renames it to `resp-N.txt.rejected` (or `resp-N.json.rejected`), and
- writes `resp-N.error.txt` saying what is wrong, with a line number for
  the marker format, and the tools the request offers when a name is
  wrong:

  ```text
  resp-6.txt was not accepted: line 1: tool "delete_everything" is not offered by this request; it offers: read_file, write_file, ...
  ```

and keeps waiting. Write a fixed `resp-N.txt` or `resp-N.json` the same
way; once it is accepted `resp-N.error.txt` is removed. Accepted answers
stay in the directory, so it is also a record of the whole session.

### Notes

- One request at a time, as for `pasclaw relay` with a provider: while an
  answer is pending the worker does not take the next request. Run more
  file workers on other directories for more sessions at once.
- A request the gateway sends again (the worker reconnected while waiting)
  keeps its number and files, and is answered from the same `resp-N`.
- If the gateway gives up first (`relay_wait_timeout_ms`), the late answer
  is still posted and the gateway drops it; the turn has already ended with
  a timeout. Set the timeout above how long an answer can take.
- A next-prompt suggestion (`options.kind` `"suggestion"`) is answered
  empty at once and writes no file, so nobody is asked to guess the next
  message by hand. Start the worker with `--suggestions` to get them as
  `req-N.json` like any request (the next turn's delta is still against
  the turn before).
- Test: `make test-relay-file-worker` (the parser, the validator, the
  delta and suggestions) and `make test-relay-file-worker-e2e` (a real gateway and file
  worker: a tool round, a bad answer then a fixed one, the final reply).

## Catalog row

```jsonc
// in config.json
{
  "providers": [
    {
      "name":     "relay",
      "kind":     "relay",
      "api_base": "",
      "api_key":  "",
      "model":    "llama-3.2-3b-instruct"   // pin a default; workers advertise this
    }
  ],
  "default_provider": "relay"
}
```

`api_base` and `api_key` are unused (the queue is in-process, workers
auth with the gateway token). `model` is what `Provider.Chat()` will
match against worker capabilities when the agent loop doesn't override.

## Status

| Piece | State |
|---|---|
| Queue (`PasClaw.Gateway.RelayQueue`) | V1 landed |
| Provider (`PasClaw.Providers.Relay`) | V1 landed |
| Catalog row (`relay` kind, `pfRelay` family) | V1 landed |
| Factory wiring | V1 landed |
| `GET /v1/relay/poll` SSE endpoint | V1 landed |
| `POST /v1/relay/respond/:id` | V1 landed |
| `GET /v1/relay/status` | V1 landed |
| Structured tool calls from workers | V1 landed (PR #318 review fix) |
| Sticky routing (KV-cache locality) | V1.1 landed |
| Reference HTML worker | Follow-up PR |
| File worker (`pasclaw relay --dir`, `PasClaw.Relay.FileWorker`) | Landed: tools, no streaming ([File worker](#file-worker-an-outside-agent-as-the-model)) |
| Studio as a worker (`PasClaw.Client.LocalModel.Worker`) | Landed: text chat, non-streaming, no tools ([local-models.md](local-models.md)) |
| Streaming back to caller | V2 |
| Persistent queue | V2 if anyone runs PasClaw as a long-lived multi-tenant service |
