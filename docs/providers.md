# Providers

PasClaw ships a catalog of 19+ LLM providers covering three protocol families. Adding a provider is a one-record append to `src/pkg/providers/PasClaw.Providers.Catalog.pas`.

## Protocol families

- **`pfAnthropic`** — Anthropic Messages API (`POST /v1/messages`), `x-api-key` header.
- **`pfOpenAI`** — OpenAI Chat Completions-compatible (`POST /v1/chat/completions`). Powers OpenAI and the bulk of hosted/local providers.
- **`pfGemini`** — Google Gemini `generateContent` REST API, `x-goog-api-key` header.
- **`pfPlaceholder`** — catalog slot for known providers not wired in this build.

All three protocols stream via SSE.

## Auth schemes

| Scheme | Header |
|---|---|
| `asBearer` | `Authorization: Bearer <key>` |
| `asNone` | no auth header (local Ollama / vLLM) |
| `asHeader` | raw key in the catalog-specified header name |

## Catalog

| Provider | `kind` | Family | Default base | Default model | Auth |
|----------|--------|--------|--------------|---------------|------|
| Anthropic | `anthropic` | Anthropic | `https://api.anthropic.com` | `claude-opus-4-7` | `x-api-key` header |
| OpenAI | `openai` | OpenAI-compatible | `https://api.openai.com` | `gpt-4o-mini` | Bearer |
| OpenRouter | `openrouter` | OpenAI-compatible | `https://openrouter.ai/api` | provider-selected | Bearer |
| Zhipu (GLM) | `zhipu` | OpenAI-compatible | `https://open.bigmodel.cn/api/paas` | `glm-4` | Bearer |
| DeepSeek | `deepseek` | OpenAI-compatible | `https://api.deepseek.com` | `deepseek-chat` | Bearer |
| Volcengine (Doubao/Ark) | `volcengine` | OpenAI-compatible | `https://ark.cn-beijing.volces.com/api` | provider-selected | Bearer |
| Qwen (DashScope) | `qwen` | OpenAI-compatible | `https://dashscope.aliyuncs.com/compatible-mode` | `qwen-max` | Bearer |
| Groq | `groq` | OpenAI-compatible | `https://api.groq.com/openai` | provider-selected | Bearer |
| Moonshot (Kimi) | `moonshot` | OpenAI-compatible | `https://api.moonshot.cn` | `moonshot-v1-32k` | Bearer |
| MiniMax | `minimax` | OpenAI-compatible | `https://api.minimax.chat` | provider-selected | Bearer |
| Mistral | `mistral` | OpenAI-compatible | `https://api.mistral.ai` | `mistral-large-latest` | Bearer |
| NVIDIA NIM | `nvidia` | OpenAI-compatible | `https://integrate.api.nvidia.com` | provider-selected | Bearer |
| Cerebras | `cerebras` | OpenAI-compatible | `https://api.cerebras.ai` | provider-selected | Bearer |
| Novita AI | `novita` | OpenAI-compatible | `https://api.novita.ai` | provider-selected | Bearer |
| Xiaomi MiMo | `mimo` | OpenAI-compatible | set `api_base` in config | provider-selected | Bearer |
| xAI Grok | `xai` | OpenAI-compatible | `https://api.x.ai` | provider-selected | Bearer |
| LM Studio (local) | `lmstudio` | OpenAI-compatible | `http://localhost:1234` | required during onboarding | none |
| Ollama (local) | `ollama` | OpenAI-compatible | `http://localhost:11434` | required during onboarding | none |
| vLLM (local) | `vllm` | OpenAI-compatible | `http://localhost:8000` | required during onboarding | none |
| LiteLLM proxy | `litellm` | OpenAI-compatible | set `api_base` in config | provider-selected | Bearer |
| Google Gemini | `gemini` | Gemini | `https://generativelanguage.googleapis.com` | `gemini-1.5-flash` | `x-goog-api-key` header |

The source of truth is `src/pkg/providers/PasClaw.Providers.Catalog.pas`. To add a provider, append a `TProviderCatalogEntry` record.

## Authentication

```sh
pasclaw auth login anthropic       # prompt for API key, store in providers[].api_key
pasclaw auth logout anthropic
pasclaw auth status                # show which providers have keys
```

To set the fallback chain, edit `fallbacks` in `config.json` directly:

```json
"fallbacks": ["openai", "gemini"]
```

Per-provider entry in `config.json`:

```json
"providers": [
  {
    "name":     "anthropic",
    "kind":     "anthropic",
    "api_base": "https://api.anthropic.com",
    "api_key":  "sk-ant-...",
    "model":    "claude-opus-4-7"
  }
]
```

`name` is operator-facing (referenced by `default_provider` and `fallbacks[]`); `kind` selects the catalog entry. You can register the same `kind` under multiple `name`s — e.g. one OpenAI entry pointed at the real OpenAI and another pointed at a LiteLLM proxy.

## Model selection

```sh
pasclaw model show
pasclaw model set claude-opus-4-7
pasclaw model add openai gpt-4o-mini
pasclaw model refresh anthropic              # GET /v1/models → cache
pasclaw model refresh --all
pasclaw model list openai                    # show cached roster
```

`model refresh` hits the provider's live `/v1/models` endpoint (supported on Anthropic / OpenAI / Gemini / xAI / Groq / OpenRouter / DeepSeek / Mistral / Moonshot / Cerebras / Ollama / vLLM / LM Studio — anything in the catalog), caches the result under `$PASCLAW_HOME/cache/models/<provider>.json`, and shows the count.

`pasclaw onboard` runs the same fetch automatically once you've entered the API key and presents a numbered picker over the top 12 newest models. Discovery fails gracefully when the endpoint is unreachable — the wizard falls back to free-form text input.

## Fallback chain

```json
{
  "default_provider": "anthropic",
  "fallbacks":        ["openai", "gemini"]
}
```

When the primary returns `429` / `5xx` / network / TLS error, PasClaw walks `fallbacks[]` in order, calling each `name` in turn until one returns `2xx` or all fail. Single-provider failure surfaces directly when `fallbacks[]` is empty.

### Retries

Before the fallback walk, a `408` / `429` / `5xx` from the primary is retried on the same provider, up to `provider_retry_attempts` times (default `2`; `0` turns it off). So is a call the transport lost half way: a stall past the wait (`Operation too slow`, a read timeout), a reset or closed connection, or a stream that ended before its last event (Anthropic's `message_stop`, OpenAI's `finish_reason` / `[DONE]`). Other network and TLS errors are not retried here: a missing gateway or an unresolvable host fails the same way again, and the fallback walk covers "this provider is down". A `4xx` other than `408` / `429` is never retried.

Every model call streams when the provider can (Anthropic and the OpenAI-compatible ones), whether or not anything shows the text as it comes — `pasclaw agent`, the gateway, channels and subagents alike — so bytes keep flowing while a long answer is written. A call that is not streamed (Gemini, or a provider without streaming) waits up to `provider_timeout_seconds` (default `600`, at least `30`) for the whole answer; a stream gives up after that long with no bytes at all. Requests go out as HTTP/1.1 on every TLS backend (`api.anthropic.com` answers HTTP/1.0 with `426 Upgrade Required`).

The wait before each try is `provider_retry_backoff_ms` (default `750`, doubling each time), or what the provider asked for when that is longer: Gemini's `RetryInfo.retryDelay` in the error body, or a `Retry-After` / `retry-after-ms` header (OpenAI, Anthropic and compatible servers). A per-minute limit asks for seconds and gets them. A wait longer than `provider_retry_max_wait_ms` (default `60000`) gets no retry at all — a daily quota asks for hours — so the fallback walk, or the error, comes at once. Stop ends a wait in progress.

For embedders the same chain is available code-driven via `Agent.SetProvider(...)`.

## Thinking

`"thinking"` in `config.json` (`default` / `off` / `low` / `medium` / `high`; Settings → Models & providers → Thinking; live) says how hard the model of an agent turn is asked to think. `--thinking LEVEL` on `pasclaw agent` and a `"thinking"` field in one `/v1/chat/completions` request (the web UI's Parameters panel) override it for that run or turn. The web UI and Studio also put the chat's level one click from the model picker, and `GET /v1/models` tells them which models take a level: see [Gateway → Thinking level in the chat](./gateway.md#thinking-level-in-the-chat).

**`default` sends nothing.** The request is byte for byte what it was before the setting, and the provider's own default applies (`src/tests/thinking_tests.pas` holds every provider's default-level body against what the previous release sent). Every other level is mapped per provider and per model, and **a model the provider unit does not know gets nothing** rather than a parameter it might refuse:

| Provider | `low` / `medium` / `high` | `off` |
|---|---|---|
| Anthropic, 3.7 and 4.0–4.5 models | `thinking: {type: "enabled", budget_tokens: 2048 / 8192 / 16384}`; `max_tokens` is raised so the budget fits under it; no `temperature`; on the 4.x models with tools, the `anthropic-beta: interleaved-thinking-2025-05-14` header so the model thinks between tool calls | `thinking: {type: "disabled"}` |
| Anthropic, 4.6 and later (and the Fable and Mythos models) | `thinking: {type: "adaptive", display: "summarized"}` (no `display` on 4.6) with `output_config: {effort: <level>}`; thinking between tool calls needs no header there | `thinking: {type: "disabled"}` where the model takes it (Opus 4.6–4.8 and 5, Sonnet 4.6 and 5, Haiku 5.5); elsewhere, where thinking cannot be turned off, `output_config: {effort: "low"}` |
| OpenAI-compatible (Chat Completions) | `reasoning_effort: <level>` for the o-series (not `o1-mini` / `o1-preview`), `gpt-5` and later (not the `-chat` models), `gpt-oss`, `gemini-2.5` / `gemini-3` through an OpenAI-compatible route and `grok-3-mini` (`low` / `high` only); any model on OpenRouter | the least the model takes: `none` (`gpt-5.1` and later, `gemini-2.5-flash`), `minimal` (`gpt-5`), else `low`; nothing on OpenRouter; `none` for any model on Ollama, so a thinking model (`qwen3`, `deepseek-r1`) answers without reasoning (the other levels are not sent to Ollama) |
| Gemini | `generationConfig.thinkingConfig`: `thinkingBudget` `2048` / `8192` / `24576` on 2.5, `thinkingLevel` on 3 and later (`medium` is `high` on `gemini-3-pro`), both with `includeThoughts: true` | `thinkingBudget: 0` on 2.5 Flash, `128` on 2.5 Pro; `thinkingLevel: "minimal"` on 3 Flash, `"low"` on 3 Pro |
| Relay | `options.thinking_level` in the envelope; the worker's own provider maps it | the same |

A forced tool call (`tool_choice` `required` or a tool's name) goes without thinking on Anthropic: the API refuses the pair.

**A refusal does not break the turn.** A `400` that names what the level added is asked again once without it, and the answer is remembered for that endpoint and model until the process ends: Anthropic steps down from the beta header (kept thinking) to no thinking at all; an OpenAI-compatible server that does not know `reasoning_effort`, and a Gemini model that refuses `thinkingConfig`, get the request without the field from then on.

**Thinking blocks go back with the tool results.** With thinking on, Anthropic wants the `thinking` and `redacted_thinking` blocks that came before a `tool_use` returned unmodified, signatures included, in that assistant turn. Each tool round keeps them as an opaque blob beside its message (the same way Gemini's `thoughtSignature` rides on a tool call) and the Anthropic builder puts them back ahead of the turn's text and `tool_use` blocks. Only the turn in progress hands blocks back: earlier turns' are left out, oldest first, which the API allows, because PasClaw does not resend earlier history the way it was first sent. On the adaptive models, whose API checks that a block returns in the conversation that made it, the blocks go with `thinking.block_binding.prefix_mismatch_behavior: "drop_block"` and the `thinking-binding-controls-2026-08-01` beta header, so a block that no longer fits (the system prompt gained its progress notes, the history was compacted) is dropped by the API instead of failing the request. On a budget model a tool round whose blocks are gone (a fallback provider answered it, the level changed mid-turn, compaction rewrote the turn) makes the rest of that turn go without thinking rather than send a turn the API would refuse. The blob is kept in the session file only for the turn in progress, never in the transcript log or an export, and never reaches a reader of `/v1/sessions`.

**What the model thought is shown and kept.** Thinking a response carries (Anthropic `thinking` blocks, a compatible server's `reasoning_content` or `reasoning`, Gemini's thought summaries) is never part of the reply: it is not in the content, not sent back to a model as text, not read aloud and not copied with the reply. It is streamed to the chat per round and stored, capped at 12 KB per round, with the round's message, so the web UI and Studio show a Thinking block before the tool calls it led to and before the answer, also after a reload ([Gateway → thinking](./gateway.md#thinking-between-tool-calls)). A model that returns no thinking shows none; nothing is added to the prompt to make it narrate.

Thinking is billed as output. Anthropic and OpenAI report it inside their output counts; Gemini reports `thoughtsTokenCount` apart from `candidatesTokenCount`, and both are now counted as output tokens.

The OpenAI provider speaks Chat Completions only, not the Responses API, so there are no reasoning items to carry between rounds.

## Prompt caching

On by default for Anthropic and OpenAI. The Anthropic request builder emits `cache_control: { type: "ephemeral" }` on the system prompt, the trailing `tools[]` entry, the last block of the last message and the last block of the message the previous call marked, so each call reads what the one before it wrote (all 4 breakpoints). What changes from call to call — the turn's clock, the working directory's top-level listing, the working state from prior turns and, from a turn's second round, the progress ledger — goes in one unmarked text block after the last mark (the call note), never into the system prompt or a stored message, so the system prompt, the tools and the history before the last message are byte-identical across a turn's rounds and across turns. Providers other than Anthropic still get them in the system prompt. OpenAI gets `prompt_cache_key` anchored to the persistent session id so each conversation routes to its own cache bucket.

Cache hit / write tokens roll up in `pasclaw status` (`cache: on, N read / M written`) and surface inline in the per-turn `[tokens in=… out=… cache_r=… cache_w=…]` summary.

```json
"prompt_cache": { "enabled": true, "ttl": "5m" }
```

Set `"ttl": "1h"` for the Anthropic extended-TTL bucket. Disable entirely with `"enabled": false`. Gemini caching is not yet wired — implicit caching applies automatically on supported models.

## Auto-router (cheap-tier routing)

```json
"auto_router": {
  "enabled":         true,
  "easy_provider":   "groq",
  "easy_max_tokens": 500
}
```

Heuristic classifies each user message as easy / abstain / hard from three signals: hard-keyword markers (`implement`, `refactor`, `debug`, `fix bug`, `write tests`, `optimize`), token count over `easy_max_tokens`, and tool-mix gate (when `shell_exec` / `execute_code` / `fs_write` are in the registry, ambiguous one-word messages abstain because they might mean "go run the script").

Only when all three agree on **easy** does the agent swap providers for that turn. The original primary is automatically prepended to the fallback chain so a misclassified easy that the cheap provider fumbles falls back transparently.

Each routed turn surfaces `(routed -> <provider>, auto-routed)` in the assistant header so it's never invisible.

## Server-side capabilities

Auto-detected per provider on supported routes:

- **Gemini native search grounding** — server-side `google_search` tool, default-on for Gemini 3+ in the function-calling combo. A free-tier key has no grounding, and Gemini refuses a grounded request from it with a `429` that names no quota; PasClaw then sends the request once more without `google_search`, and when that goes through it stops sending it for that key for the rest of the process (logged once). Set `gemini_server_tools.google_search` to `false` to skip the first try.
- **Gemini 3 `thoughtSignature`** — round-tripped on `functionCall` parts for tool-use continuations; server-side `call_id` → signature cache on `/v1/responses` so stock OpenAI clients (Codex CLI etc.) keep signatures across turns.
- **OpenAI `web_search_options`** — server-side web search, default-on for genuine OpenAI endpoints only (compatibility shims skip it).
- **Perplexity Sonar citation collation** — one synthesised answer plus the source URLs the model consulted.

## Pictures

A picture in a user message (sent to the gateway as an `image_url` / `input_image` part; see [Gateway → Pictures](./gateway.md#pictures-on-the-openai-routes)) is sent as real image content:

| Family | How the picture goes out |
|---|---|
| Anthropic | an `image` block, `source: {type: "base64", media_type, data}`, before the message's text block |
| OpenAI Chat Completions (OpenAI and every compatible backend: OpenRouter, Groq, Ollama, vLLM, LM Studio, ...) | the message's `content` becomes parts: a `text` part, then an `image_url` part per picture with a `data:` URL |
| Gemini | an `inlineData` part (`mimeType`, `data`) per picture after the text part |
| Relay | refused: the relay protocol carries text only, so the gateway answers `400 "this model does not accept images"` and the provider itself returns a 400 rather than drop them |

A message with only pictures gets no empty text block or part. Whether a given model can read pictures is not known to PasClaw: a text-only model on an OpenAI-compatible server is sent them and its own error comes back. PasClaw has no OpenAI Responses-API provider; `/v1/responses` requests go through the families above.

## Minimal local-provider configs

Ollama:

```json
{
  "default_provider": "ollama",
  "default_model":    "llama3.1:8b",
  "providers": [{
    "name":     "ollama",
    "kind":     "ollama",
    "api_base": "http://localhost:11434",
    "api_key":  "",
    "model":    "llama3.1:8b"
  }]
}
```

vLLM:

```json
{
  "default_provider": "vllm",
  "default_model":    "your-model",
  "providers": [{
    "name":     "vllm",
    "kind":     "vllm",
    "api_base": "http://localhost:8000",
    "api_key":  "",
    "model":    "your-model"
  }]
}
```

LM Studio works the same way — `"kind": "lmstudio"`, `"api_base": "http://localhost:1234"`.

## Adding a provider

1. Append a record to `src/pkg/providers/PasClaw.Providers.Catalog.pas`:

   ```pascal
   (Name: 'mycorp';
    Family: pfOpenAI;
    DefaultBase: 'https://api.mycorp.example/v1';
    DefaultModel: 'mc-large';
    AuthScheme: asBearer;
    AuthHeader: '';
    Description: 'MyCorp hosted LLM')
   ```

2. Rebuild. `pasclaw onboard` and `pasclaw auth login mycorp` pick it up automatically.

For a genuinely new protocol family (not OpenAI / Anthropic / Gemini compatible), add an HTTP client unit under `src/pkg/providers/` mirroring `PasClaw.Providers.Anthropic.pas` and wire it through `PasClaw.Providers.Factory.pas`.

## See also

- [Configuration](./configuration.md) for `providers[]` / `fallbacks[]` / `auto_router` / `prompt_cache`.
- [Gateway and OpenAI-compatible API](./gateway.md) for how the gateway uses the same provider chain server-side.
- [Embedding in your own app](./embedding.md) for code-driven `SetProvider` in embedders.
