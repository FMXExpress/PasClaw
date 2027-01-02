# Gateway and OpenAI-compatible API

PasClaw ships an Indy-based HTTP server with two entry points sharing the same `TGatewayServer` implementation:

- `pasclaw gateway` — full surface: web UI, OpenAI-compatible endpoints, inspection routes, cron scheduler, optional channels.
- `pasclaw serve` — focused wrapper that prints copy-pasteable OpenAI client config on startup. Same server, smaller framing.

## Running

```sh
pasclaw gateway
pasclaw gateway --addr 0.0.0.0 --port 8088
pasclaw gateway --telegram --token <BOT_TOKEN>
pasclaw gateway --line                              # also $PASCLAW_LINE_TOKEN + $PASCLAW_LINE_SECRET
pasclaw gateway --whatsapp                          # also $PASCLAW_WHATSAPP_*
pasclaw gateway --matrix                            # also $PASCLAW_MATRIX_HOMESERVER + $PASCLAW_MATRIX_TOKEN
pasclaw gateway --irc                               # also $PASCLAW_IRC_*
pasclaw gateway --email                             # SMTP send + IMAP poll
pasclaw gateway --mcp-port 9090                     # spawn a second MCP-only listener (--mcp-allow-write opts in to mutating tools)
pasclaw gateway --no-mcp-ask-agent                  # take ask_agent off /mcp (on by default)
pasclaw gateway --no-tools --no-mcp --no-hashline
pasclaw gateway --max-iter 40                       # step limit per turn (default: max_iterations, else 25)

pasclaw serve
pasclaw serve --addr 0.0.0.0 --port 8088
pasclaw serve --debug
pasclaw serve --max-iter 40
pasclaw serve --no-tools --no-mcp --no-hashline
```

`--max-iter` is the step limit of one turn. Both `pasclaw serve` and `pasclaw gateway` take it. Without the flag the limit is `max_iterations` from `config.json` (Settings → Agent → Step limit → **Steps per turn**), and 25 when that is `0` or unset. A saved change applies to the next turn with no restart; a gateway started with `--max-iter` keeps the flag's number until it is restarted. A turn that reaches it ends with the model's own summary of where it got to, then a one-line notice; see [Architecture → Step limit](./architecture.md#step-limit) and `max_iterations_wrapup` in [Configuration](./configuration.md). A streamed turn whose client disconnects is stopped before its next step, and a tool the model asks for in between is not run; the log says so (`chat/completions: turn ended -- client disconnected after N step(s) and M tool call(s)`) and does not count it as a step-limit stop.

Default bind: `127.0.0.1:8088`. Override via `gateway.bind_addr` / `gateway.port` in `config.json` or `--addr` / `--port` per run.

## Route table

| Route | Method | Purpose |
|-------|--------|---------|
| `/` | GET | Embedded single-page web UI (`src/pkg/gateway/webui.html`). |
| `/v1` | GET | JSON index listing gateway routes. |
| `/v1/health` | GET | Health check with PasClaw version. |
| `/v1/version` | GET | Version + build metadata. |
| `/v1/update` | GET | What `pasclaw update` would do: `current`, `latest`, `release_url`, `available`, `asset`, `size`, `platform`, `build` (only on the [Windows XP build](windows-xp.md#updating): `winxp-x86`), `can_install` and, when it cannot, `blocker` (in a container, whose binary comes from its image; a folder this user cannot write; no release build for the platform, or on the Windows XP build a release with no `-winxp-x86.zip`), `in_container`, `can_restart`, `installed`. `error` when GitHub could not be asked. |
| `/v1/update` | POST | Install the latest release as `pasclaw update` does (the platform's asset, its sha256 checked). Linux: the binary is replaced and `restart` is `true`; Windows: the installer opens on the PasClaw machine (`installer`); the Windows XP build replaces its `pasclaw.exe` itself (`installer` and `restart` both `false`: restart it by hand). 409 when it cannot install here, is already up to date, or another install runs. |
| `/v1/update/restart` | POST | After an install on Linux: 202, then PasClaw starts the new binary in the same process (same pid; every inherited descriptor closed on exec so the ports are free). 409 with no install to restart into; 501 where it is not done (Windows, Delphi builds). |
| `/v1/status` | GET | Default provider/model + provider, MCP, cron, skill, tool counts. |
| `/v1/tools` | GET | Registered tool descriptors. |
| `/v1/context` | POST | What the next `/v1/chat/completions` turn puts in front of the model, by part — system prompt sections, tool schemas (built-in / MCP), messages — as token estimates. Takes the chat request's body. See [below](#v1context--the-context-breakdown). |
| `/v1/suggest` | POST | A guess at the user's next message after the chat's last reply, for a client to show grey in its empty composer. One short model call, no tools, nothing saved. See [below](#v1suggest--the-next-prompt-guess). |
| `/v1/suggest/feedback` | POST | `{"session","accepted"}`: whether the last guess for that chat was taken, for the counts in `/v1/stats`. |
| `/v1/rerank` | POST | Order `documents` by relevance to `query` (`top_n`, `return_documents`; `texts` is accepted for `documents`). `rerank_backend` picks the reranker: `local` (the ONNX cross-encoder, on-host), `llm` (the chat model), `auto` (local when provisioned, else llm). A decision model replaces it only where a recorded bench showed it does better; the response's `model` says which answered. See [Decision models](./decision-models.md). |
| `/v1/mcp` | GET | The MCP servers in `config.json` as saved (`name`, `cmd`, `args`, `enabled`; never `env`), and for each one this gateway started, its connection: `state` (`connecting`, `ready` or `failed`), `protocol_version`, `negotiation`, `server_name`, `server_version`, and `error` when it failed; `needs_auth: true` when it failed for want of a sign-in, and `sign_in` (`pending`, `done`, `failed`, with `sign_in_error`) once one was started. `apply` marks an entry the running gateway has not taken up -- enabled but never started here, started with another command, arguments, environment or code mode, or turned off while it runs; a server removed from `config.json` that still runs is listed last with `removed: true` -- as `"pending"` (it applies when no turn runs, or at `POST /v1/mcp/apply`), or `"restart"` under `--no-mcp`. `live_apply` says whether MCP changes apply while the gateway runs (true unless it runs with `--no-mcp`): a server added or turned on connects, one changed starts again, one turned off or removed stops, tools and all. |
| `/v1/mcp/apply` | POST | Take up the MCP servers in `config.json` as it is on disk: what `pasclaw mcp add`/`remove` send after writing it, and the MCP tab's Refresh, for a hand edit. Applied at once when no turn runs (`applied: true`, with `connected` and `stopped`), else when the running turns end (`pending: true`). 409 under `--no-mcp`. |
| `/v1/mcp/auth` | POST | `{"name"}`: start the OAuth sign-in to a configured URL server (one with no Authorization of its own), or give back the one already waiting. Answers `state` (`pending`), `authorize_url` (the server's login page, to send a browser to) and `redirect_uri` (the loopback address the browser comes back to). Once the browser comes back, the tokens are stored and the server connects again, with no restart ([MCP → Authorization](./mcp.md#authorization-oauth)). 404 for an unknown server, 400 for one that does not sign in, 502 when discovery or the client registration fails. |
| `/v1/mcp/auth?name=` | GET | Where a server's sign-in is: `state` `none`, `pending` (with `authorize_url`), `done` or `failed` (with `error`). |
| `/v1/mcp/auth/redirect` | POST | `{"name","address"}`: the address a browser on another computer ended on after the sign-in, taken as if the redirect had arrived. 400 when no sign-in waits, or the address is not this sign-in's answer (it keeps waiting). |
| `/v1/mcp/reconnect` | POST | `{"name"}`: connect a server whose connect failed again, for one signed in to from the terminal while the gateway runs. 409 when it is connecting or connected. |
| `/v1/mcp/directory` | GET | The pasclaw.dev MCP directory, for the MCP pages' **Directory** and their Add form: `servers` (`slug`, `name`, `summary`, `transport`, `category`, `tags`), `source` (`hub`; `cache` when the directory can't be read and the last list is given; `built-in` with none, the bundled servers), `fetched_at` (unix seconds), `stale`, `error` (why the directory couldn't be read), `site` (for a server's page, `<site>/mcp/<slug>`), `ttl`. Kept for 6 hours in memory and in `<home>/cache/mcp-directory.json`; `?refresh=1` reads the directory again. `PASCLAW_MCP_HUB_URL` points it at another registry. |
| `/v1/mcp/directory/<slug>` | GET | One server of the directory, in `/v1/mcp/catalog`'s shape (to fill the Add form) plus `slug`, `display_name`, `description_markdown`, `install_snippet`, `category`, `tags`, `hub_transport`, `source`. A server PasClaw bundles keeps its tested sign-in (Replicate: OAuth). 404 none of that name, 422 a transport PasClaw can't connect to, 502 the directory can't be read. Kept 6 hours; `?refresh=1` reads it again. |
| `/v1/mcp/refresh` | POST | `{"name"}`: a server connected again and its tools listed afresh, not from the tools list the gateway keeps (12 hours), for a server that changed its tools. Its tools are taken back until it lists them; `GET /v1/mcp` shows it connecting, then ready. 409 while a turn runs (its tools are in use), with `--no-mcp`, or a server turned off; 404 no such server. |
| `/v1/mcp/catalog` | GET | The bundled MCP catalog, for the MCP tab's **Start from the catalog**: per entry `name`, `description`, `transport` (`http` or `stdio`), `cmd` (the URL, or the command), `args`, `env_var` (the variable a token is read from, never a value), `auth_format`, `requires_oauth`, `docs`. Offline; `pasclaw mcp catalog` is the way to the pasclaw.dev hub. |
| `/v1/cron` | GET | Cron entries (`id`, `spec`, `skill`, `args`, `channel_kind`, `channel_target` masked to `•••` when set, `enabled`, `last_fired`: the unix time of the slot the scheduler last ran it for, or `null`). |
| `/v1/background` | GET | Background jobs on this gateway, every chat's: subagents from `spawn_background` and commands from `shell_background`, running first, then newest first. See [below](#v1background--background-jobs). |
| `/v1/background/<handle>` | GET | One job: a subagent's transcript, or a command's output (the last 64 KB). |
| `/v1/background/<handle>/cancel` | POST | Stop a running job, the way `spawn_cancel` does. Says whether it was killed or only marked (`advisory`). |
| `/v1/background/<handle>/message` | POST | `{"text"}`: a follow-up to a finished subagent, run as a new job that continues its conversation. 202 with the new `handle`. |
| `/v1/background/<handle>/detach` | POST | Send a running `spawn` to the background: its turn stops waiting and carries on. |
| `/v1/background/detach` | POST | `{"session"}`: the same for the subagent, command or script that chat's turn is waiting on. |
| `/v1/skills` | GET | Installed skills (`name`, `id`, `description`, `kind`, `path`, `dir`). A skill whose install wrote a `.provenance.json` (ClawHub installs) also has `provenance` (`source`, `slug`, `version`, `installed_at`, `archive_sha256`) and `integrity`: `ok` when every recorded file still matches its digest, else `modified`, `incomplete`, `extra files` or `unreadable record`. Both are absent for a skill with no record. |
| `/v1/memory` | GET | Files in `workspace/memory/`: `name`, `size` and `mtime` (the modified time in Unix seconds). |
| `/v1/memory/<name>` | GET | Contents of one memory file (rejects path-traversal). |
| `/v1/config` | GET | The running config with every secret masked to `•••` (`providers[].api_key`, each value in `mcp_servers[].env` — `GITHUB_TOKEN=•••;DEBUG=•••`, the names kept — an HTTP MCP server's `args` (its Authorization header value, `Bearer •••`; a `${VAR}` marker shown as written), `gateway.token`, `web_search.api_key`, `decision_models.backends[].api_key`, `channels[].target`, `crons[].channel_target`, the values of `diagnostics.otel.headers`). `?source=file` returns `config.json` as saved instead, masked the same way: what the web UI's Settings tab edits, since a saved change other than the provider block reaches the running config only at a restart. |
| `/v1/config` | PUT | Replace `config.json` with the body, checked by parsing it as a config first. A secret sent back as `•••` keeps its saved value (list entries are matched by `name`, cron jobs by `id`); any other value replaces it. The provider, model, fallback and router settings apply at once, and so does every MCP server change when no turn is running (else when the running turns end: `mcp.pending` is true): the answer's `mcp` says which servers `connected` (added, turned on or changed) and which `stopped` (turned off or removed); `restart` lists any only under `--no-mcp`. Reading aloud (`tts`), dictation (`stt`), reply sounds (`sounds`), `permissions_ask_before`, `execute_code.default_lang`, the computer-use switches, `crons` and `maintenance.auto`/`at` apply at once too. The rest applies at the next restart. The answer says which: `applied_now` and `after_restart` list the keys that changed (dotted, such as `tts.engine`), `note` says the same in words, and `applied` is whether the provider swap went through (when it did not, the provider keys are under `after_restart`). |
| `/v1/profiles` | GET | The profiles there are to pick, for the web UI's setup: `profiles` (`name`, `description`, `builtin`, and `layers`, each body its `_inherits` chain applies in order, its secrets masked as `/v1/config` masks them; `error` when one can't be resolved), `active` (the profile this gateway runs with) and `saved` (the one `config.json` picks; empty for none, which is `stock`). |
| `/v1/onboarding` | GET, POST | Whether setup was done and a provider can be used: `done`, `done_at`, `by` (from `config.json`'s `onboarding`, written by `pasclaw onboard` and each client's setup) and `usable` (a provider this gateway has can be called: of a kind that needs no key, or with a key that is not an unset `${VAR}`). Every client opens setup by itself only when neither holds. POST `{"by": "<client>"}` records setup done by that client (`web`, `desktop`, `studio`, `fmx-desktop`; lower case, digits and `-`). |
| `/v1/tts` | GET, POST | Reading aloud. GET: what would speak a reply now: `engine` (the engine that would speak, or `off`), `setting` (what `config.json` says; empty is automatic), `automatic` (what Automatic uses, whatever is chosen: `darian` wherever it is built in), `available`, `reason` (why not, in words for a person), `has_key`, `key_source` (`config.json` or `env:REPLICATE_API_TOKEN`; never the key), `voice` (the one the engine that would speak uses), `voices` and `replicate_voice` (Replicate's), `windows_available`, `windows_voices` and `windows_voice`. POST `{"text", "voice"?}`: the text as an audio file (`audio/mpeg` from Replicate, `audio/wav` from Windows voices). The text is cleaned for speaking first: code blocks become "Code omitted.", markdown marks and link targets go, a bare URL is said as "link", and a very long reply is cut at a sentence (6,000 characters). 400 nothing to say, 503 no engine set up or the key refused (with the reason), 502 the voice service failed (with its error). See [Reading aloud](#reading-aloud). |
| `/v1/tts/config` | POST | Set reading aloud: `{"engine"?: "auto"\|"replicate"\|"windows"\|"off", "voice"?, "windows_voice"?, "replicate_api_key"?}`. Only the fields sent change. Saved to `config.json`'s `tts` and in use at once; answers with the new status. |
| `/v1/sounds` | GET | Reply sounds: the `sounds` setting (`style`, `volume`, `on_reply`, `on_ask`, `on_failed`, `on_background`), the `kinds` (`done`, `yes`, `no`, `error`, `question`, `warning`, `background`) and the `styles` (`tones`, `droid`). See [sounds.md](sounds.md). |
| `/v1/sounds/<kind>` | GET | The sound as `audio/wav` (24 kHz, 8-bit mono). `?style=tones` (default) is the earcon alone; `?style=droid&text=...` (`r2`, its older name, is taken too) adds a chatter of the text's first words (up to 300 characters, about 1.5 s). `Cache-Control: private, max-age=86400` without text. 404 an unknown kind, 400 an unknown style. |
| `/v1/sounds/classify` | POST | Which sound a reply gets: `{"text", "failed"?, "asking"?, "tool_failed"?, "background"?}` → `{"kind", "say"}`. The flags win in that order; else a word scanner reads the text after the last tool line. `say` is that final answer as plain words, for `droid`. See [sounds.md](sounds.md#which-sound). |
| `/v1/stt` | GET, POST | Speech to text. GET: what would listen now: `engine` (`whisper`, `replicate` or `off`), `setting`, `available`, `reason`, `model`, `model_present`, `runtime_ok`, `has_key`, `language`, `models` (each with `name`, `note`, `mb`, `present`) and `download` (`active`, `model`, `step`, `error`). POST: the body is the audio file (`Content-Type: audio/wav`; `?language=de` for a multilingual model), the answer `{"text"}`. WAV of any rate and channel count is read directly; other formats are converted when `ffmpeg` is on PATH. Up to 20 MB. 400 unreadable or empty audio, 503 nothing set up (with the reason), 502 the engine failed. See [Dictation](#dictation). |
| `/v1/stt/config` | POST | Set speech to text: `{"engine"?: "auto"\|"whisper"\|"replicate"\|"off", "model"?, "language"?}`. Saved to `config.json`'s `stt` and in use at once; answers with the new status. |
| `/v1/stt/model` | POST | `{"name"}`: download a Whisper model (and the ONNX Runtime when it is not loadable) in the background; 202 with the status, whose `download` reports progress. 409 for an unknown name or while a download runs. |
| `/v1/fs?path=…` | GET | Directory listing (entries with `name`, `size`, `dir` and `mtime`, the modified time in Unix seconds); defaults to `$PASCLAW_HOME/workspace`. A relative `path` here and on the routes below means the agent's workspace, as it does for the file tools, so the chat's Files menu gets the file `write_file("out.txt")` wrote; the listing reports its `path`, `workspace_root` and `cwd_root` absolute. |
| `/v1/fs/read?path=…` | GET | File contents capped at 256 KB; `truncated` flag on response. |
| `/v1/uploads?session=<chat>&name=<file>` | POST | A chat attachment: the body is the file's raw bytes (`application/octet-stream`). Saved in the workspace the file tools use at `uploads/<chat>/<name>`; answers `{"path", "name", "bytes"}` with that workspace-relative path. The name and the chat are each cut to one plain path segment (letters, digits, `.`, `-`, `_`: `My Clip (1).mp4` is saved as `My_Clip_1.mp4`, `../../x` as `x`; no dotfiles, no Windows device names), the target must lie inside the workspace before and after symlinks are resolved (403 otherwise), an existing file is never overwritten (`clip-2.mp4`), and the body is capped at 64 MB (413). 400 for an empty body or no `name`. The web UI's and the desktop's chat composers send every file that is not text here. |
| `/v1/logs` | GET | SSE tail of the gateway log buffer (1000-entry ring); recent buffer dumps first, then live. |
| `/v1/models` | GET | OpenAI-compatible model list containing the configured default model. Beside the list: `default_model` (the model a request with no `model` gets) and `thinking_level` (the `"thinking"` setting as applied: `default`, `off`, `low`, `medium` or `high`). A model entry carries `"thinking": true` or `false` when the gateway's own tables say whether that provider and model take a thinking level (see [Thinking level in the chat](#thinking-level-in-the-chat)); the field is left out where it cannot say. |
| `/v1/providers/<name>/models` | GET | One configured provider's models, for the Settings tab's model pickers: `{"provider", "kind", "source", "fetched_at", "default_model", "models": [{"id", "name"}], "error"}`. The same discovery and cache as `/v1/models` and `pasclaw model refresh` (`$PASCLAW_HOME/cache/models/<name>.json`): the cache answers when it has the list, a live fetch fills it otherwise, `?refresh=1` fetches again, and a failed fetch still returns an older cached list with the error beside it (`source` is `live`, `cache`, `relay` or `none`). The provider is looked up in the layers the next start would load (the active profile and the profiles it inherits, then `config.json` as saved, `${VAR}` markers resolved), so one added in Settings, by hand or to the profile is listed before a restart, and then in the running config; 404 for a name none of them has. No keys or URLs in the answer. |
| `/v1/stats` | GET | 5-second-cached aggregate of per-session counters (opt-in via `stats_collection_enabled`). |
| `/v1/doctor` | GET | `pasclaw doctor`'s checks on this gateway's machine, for the clients with no terminal: `{"ok", "checks": [{"name", "level": "pass"\|"warn"\|"fail", "reason"}]}`; `ok` is false when any check fails. Reads `config.json` as it is on disk now. |
| `/v1/execute-code/langs` | GET | `execute_code.default_lang` as applied and what runs here: `{"default", "auto", "auto_detail", "auto_reason", "restricted", "gated_langs", "effective", "note", "local", "langs": [{"id", "available", "interpreter"}]}` -- `auto` is what Automatic means on this machine and `auto_reason` why (`docker_python`, `docker_no_python`, `local_python`, `local_no_python`, `local_restricted`), `gated_langs` the languages that ask the operator first (the local backend with `restrict_to_workspace` on; else empty), `effective` what a script with no `lang` runs as, `note` the fallback sentence when the default is not installed. The Settings pages' Code language select. See [execute_code's language](./tools.md#the-language-lang-execute_codedefault_lang). |
| `/v1/backups` | GET | The archives in the backup directory (`backup.dir`, else `<home>/backups`), newest first: `backups` (`name`, `size`, `taken_at` from the name, `secrets`: `included`, `redacted`, `none` or `unknown`, read from the zip's member names), `dir`, `workspace` and `policy` (`keep_daily`, `keep_weekly`, `keep_monthly`, `include_secrets`, from `config.json` as saved). Files that are not backup names are left out. |
| `/v1/backups` | POST | `pasclaw backup` now: optional `{"include_secrets": bool}` (default `backup.include_secrets`), rotation by the saved keep settings. 201 with `name`, `path`, `files`, `with_secrets`, `pruned`, `redacted`. 409 while another backup, upload, delete or restore runs. |
| `/v1/backups/upload?name=` | POST | Add an archive: the body is the zip (512 MB cap, 413 above). Saved as `name` when that is a backup name not already there, else as `pasclaw-upload-<stamp>.zip`; 400 when it is not a zip. 201 with the entry as listed. |
| `/v1/backups/<name>` | GET, DELETE | Download one archive (`application/zip`), or delete it. `<name>` must be a bare backup name (`pasclaw-<workspace>-YYYYMMDD-HHMMSS.zip`; letters, digits, `-`, `_`, `.`, no `..`); anything else, or one not there, is 404. |
| `/v1/backups/<name>/restore` | POST | `pasclaw restore` into this gateway's home: `{"force": true}` overlays an existing workspace (without it, 409 with `needs_force`). Answers `files`, `workspace`, `workspace_dir`, `config_written`, `config_backup` (the `.bak`), `redacted` (keys to re-enter), `restart_required: true` and a `note`: restart PasClaw to load what came back. |
| `/v1/stats/reset` | POST | Set every saved counter back to zero; conversations are kept. The Stats tab's **Reset totals** button. |
| `/v1/chat` | POST | PasClaw JSON chat endpoint accepting `{"message":"..."}`. With `verification.scenarios` configured the response carries `verification: {ok, rounds, passed, failed, summary}`, the result of the held-out checks PasClaw ran after the model's final answer. |
| `/v1/chat/completions` | POST | OpenAI Chat Completions-compatible. A user message's `image_url` parts are sent to the model ([pictures](#pictures-on-the-openai-routes)). Streams with `stream: true`. With `verification.scenarios` configured, an answer whose held-out checks still fail ends with `[verification: … -- this answer is NOT verified …]`, streamed or not, and a non-streaming reply also carries the `verification` object. When the provider refuses (bad key, unreachable, rate limit after retries) the answer is an error, not the provider's text dressed as a reply: HTTP 502 `{"error": {"message", "type": "provider_error", "upstream_status"}}`, or with `stream: true` an OpenAI error frame then `[DONE]`. A named session keeps the user's message and gains no assistant turn for it. |
| `/v1/responses` | POST | OpenAI Responses-compatible. String or message-array `input`; `input_image` parts are sent to the model ([pictures](#pictures-on-the-openai-routes)). Streams with `stream: true`. Held-out verification is reported as on `/v1/chat/completions` when PasClaw runs the tool loop (no client-supplied `tools`). |
| `/v1/permissions` | GET | Permission requests waiting for an answer (`{"pending":[{id, session, tool, resource, args, reason, action}]}`). `action` is the exact action as text for a person: the tool's name, then one line per argument. A request appears when a `permissions` rule says `ask` during a turn, or for every call to a tool that is not read-only when `permissions_ask_before` is `always`; the same object is published as a `permission_request` desktop event. |
| `/v1/permissions/<id>` | POST | Answer one: `{"answer":"allow"}` (once), `"session"` (remember for that session), or `"deny"`. 404 once it has been answered, has timed out (`permissions_ask_timeout_sec`, then refused as unanswered), or was withdrawn because the streamed turn that raised it was stopped by its client. A streamed `/v1/chat/completions` request sent with `X-PasClaw-Asks: inline` (the web UI sends it) also gets each ask as a `: pasclaw-ask {id, tool, resource, args, reason}` SSE comment and the outcome as `: pasclaw-ask-resolved {id, answer}`, and the web UI draws it as a card in the chat; other clients never see a question they cannot show. With neither that stream nor a desktop-events subscriber, an `ask` is not asked and is refused at once. See [Security → Permissions](./security.md#permissions-ordered-rules). |
| `/v1/workflows` | GET, POST | Saved workflows; save one (the operator's saves are not staged). `/v1/workflows/<id>`: GET, PUT, DELETE. |
| `/v1/workflows/<id>/run` | POST | Run one; the body is its inputs. Every step meets the permission rules; an `ask` is refused. Answers `ok`, `error`, `nodes` (each step's `node`, `tool`, `ok`, `text`, `result`, `error`) and, when the workflow declares outputs, `outputs` (name to value) and `output_errors` for any that didn't resolve. |
| `/v1/workflows/pending` | GET | Workflows the agent saved or you imported, waiting for approval, each with its `spec`, `sha256` and `missing` (what it needs that this machine lacks). |
| `/v1/workflows/<id>/export?lang=` | GET | The saved workflow as `python` (a standalone script, `wf_<id>.py`), `pascal` (an Object Pascal program on PasClaw's engine, `wf_<id>.dpr`) or `workflow` (the portable workflow file, `<id>.pasclaw-workflow.json`), with a `Content-Disposition` file name. No key or token is in any of them. 404 for an unknown id, 400 for an unknown language. See [Export as code](./workflows.md#export-as-code). |
| `/v1/workflows/<id>/app` | POST | `{"kind": "html\|python\|fpc\|delphi", "project": "name"}`: make the saved workflow an app -- a new project (a free name) whose app runs it. Answers `project`, `kind`, `open` and `app`; desktops are told. 404 for an unknown id, 400 for an unknown kind. See [Make it an app](./workflows.md#make-it-an-app). |
| `/v1/workflows/import` | POST | A workflow file as the body; `?as=<id>` renames it, `?replace=1` replaces a workflow of that id. Validated, then **staged for approval** like an agent's workflow (never saved here). 200 `{staged, id, sha256, replaces, missing}`; 409 `{error, clash, id}` when the id is taken; 400 with the reason for a bad file. See [Sharing workflows](./workflows.md#sharing-workflows). |
| `/v1/workflows/pending/approve`, `/v1/workflows/pending/reject` | POST | `{"id", "sha256"?}`. A `sha256` that no longer matches the staged file refuses the approval. See [Workflows](./workflows.md#approval). |
| `/mcp`, `/v1/mcp/rpc` | POST | MCP JSON-RPC endpoint when PasClaw is acting as an MCP server. Each saved workflow is served as the tool `wf_<id>`. Also `ask_agent`, a full agent turn whose answer is the result: on by default, off with `--no-mcp-ask-agent` or `gateway.mcp_ask_agent: false`. It reaches what `/v1/chat/completions` already reaches, behind the same token ([MCP → ask_agent](./mcp.md#ask_agent-asking-pasclaws-agent)). Another MCP server's tool (`server__tool`, needs `--mcp-allow-write`) answers with that server's whole `tools/call` result -- every content block, `structuredContent`, `isError` -- with only a binary block over 4 MiB of base64 left out and a note. A tool it does not serve is `-32601` "tool not exposed: <name> (why)", with `error.data.reason` (`not_read_only`, `unknown`, `needs_operator`, `not_listed`) ([MCP → HTTP endpoint](./mcp.md#http-mcp-endpoint)). |

## Embedded web UI

`/` serves a single-page vanilla ES2020 app (no JS toolchain, no bundler — `src/pkg/gateway/webui.html` is `{$R webui.res}`'d into the binary). It has a dark and a light theme: it follows the operating system's setting until you use the sun/moon button in the app bar, then remembers your choice. On a narrow screen the tab strip scrolls sideways and the chat list, and the chat's right column, open over the transcript. The main tabs:

| Tab | Purpose |
|---|---|
| **Chat** | SSE-streamed conversation. Tool activity surfaced inline, as tool cards, whose arguments, result and error are drawn for reading (`tool-view.js`, shared with the web desktop): JSON as a tree that folds, JSON inside a string unwrapped in place and an MCP result's `content` envelope down to what it holds, a multi-line string (a script, a file's content) as a block with its line breaks, labelled with its `lang`; URLs as links, in a value or inside text, and in a result an image's URL with its picture, opening full size (by its extension, or by a key that names a picture: `coverUrl`, `thumbnails[]`, `images[].url`; a probe that does not load is taken away; at most 24 a part), a `data:image` drawn anywhere; text that is not JSON left as text, its URLs links, ANSI colours out; **Raw** shows a part as it came and **Copy** copies that; a reopened chat rebuilds them from the stored transcript (each call and its result, titled as they streamed, with the full arguments and result), so a project conversation, or a chat from the CLI or the desktop, keeps them across a reload. Chats are saved on the gateway (`workspace/sessions/`, the store the CLI and TUI use). You can open another chat, or start a new one, while a turn runs: the turn keeps going and is saved into the chat it was asked in, which the list marks with a dot until it finishes. The context button in the toolbar shows how much context the conversation uses (`6k · 7.5%`). A **right column**, the chat list's mirror, opens from the toolbar's last button or Ctrl+. (Cmd+.), and is remembered with its width and folded panes; its panes are about the open chat, each folding on its head: **App**, shown for a chat that is building a project's app -- one [linked to a project](#conversations-linked-to-projects) (the agent created the project, wrote its app with `project` action `app`, or wrote a file into its `app/` folder in this chat), or the desktop's own project conversation, `desktop-<project>`: the project's app from `GET /v1/apps/<project>`, **Building…** until its `app.json` exists, then live in a frame from the keyed `url` that answer carries, `/apps/<project>/~<key>/` (on the apps origin when the gateway has `--apps-port`; see [the frame key](desktop.md#the-frame-key), which lets the app's ES modules, imports and fetches of its own files through) sandboxed as the desktop frames it, `allow-scripts allow-forms allow-pointer-lock` and never same-origin, with its `pasclaw.js` state store answered through the column for that project only and what it throws passed on to the gateway for the agent ([runtime errors](desktop.md#runtime-errors)), reloaded when the agent changes it (the `app-updated` event; held, with a **Reload** offer, while the app has unsaved input), **Reload**, and **Open in a window** (`/desktop?open=<project>`: the desktop opens in a new tab with that app's window, or a process app's Run window, on it -- see [Opening an app from a link](desktop.md#opening-an-app-from-a-link); or the app's own URL when apps have their own origin). The pane frames an app as soon as it shows, unless **Start automatically** (a switch under the app, remembered per project in the browser) is off for it, or the app was starting when the page last stopped -- a heavy app, a WebGPU game, can take the tab down, and starting it on every load keeps it down: just before framing an app the pane records it as starting in `localStorage`, and clears that once the page has stayed up and drawing for 8 s after the frame loaded (or closes normally after that). Either way it shows the app's name and **Start** instead, saying why in the second case; a live reload waits for Start. A process app (`python`, `fpc`, `delphi`) gets the desktop's Run window in the pane: where it runs (on the PasClaw host, in a container, or on a remote Docker host), its command, its declared network and env, **Run** -- which asks the gateway first without consent and shows the exact command from its 409, the host and the permissions in the pane before **Run it** -- **Stop**, **Open** (a server it starts opens in the pane's frame, with a link to open it in a new tab) and its run log, refreshed every 3 s while the pane shows it. **New app** (in the column's head, the App pane's head and the empty chat) asks for a name and what the app should do in a form in the page, makes the project (`POST /v1/projects`), opens its conversation `desktop-<slug>` and sends the idea as its first message, so the agent builds it beside the chat; a project conversation's turns go as the desktop sends them (`session_context`, its title, the project named in `system`). **Projects** lists the projects (`GET /v1/projects`) and opens one's conversation with its app. The page reads the desktop feed with `?passive=1` once it needs it (a turn, an app on screen, New app); **Background**: this chat's jobs from `/v1/background` (those whose `session` is this chat's id) with their state and elapsed time, refreshed every 2 s while one runs and the pane is open, each opening on the Background tab, or "No background work in this chat"; **Context**: the breakdown (`/v1/context`), which the context button and `/context` open the column on; **Parameters**: the per-chat system prompt (and its presets), temperature and max tokens, which the Parameters button opens it on. At 1024 px opening the column puts the chat list away until it closes; on a phone it is a drawer from the right over the transcript, put away by a tap beside it. **Files** lists the files the agent wrote in this chat and downloads them. Replies render markdown, tables included, and each code block has a Copy button. Links: `[text](url)`, and a bare URL or `<url>` too, without the sentence's punctuation; `[1](url)` is a citation, drawn as a numbered pill (numbered by first use, whatever number the model wrote), and a reply that cites ends with its **Sources**, each a card with the site and the path. Images: one whose URL a tool in that turn returned (the art an MCP server made, a screenshot; known from the turn's tool records, never from a `⎿` line in the reply's text, which the model can write) shows inline, a link to the full size, and so does one from the gateway itself, a `data:` image, or a host you allowed; any other image the model wrote waits behind **Show** and **Always from <host>** (remembered in this browser), because loading it would tell its server whatever the URL carries, and a prompt injection can put what the model read into one. A paragraph that is only an image's URL is that image. While a reply streams the transcript follows it only if you are at the bottom; scroll up and it stays put, with a **Latest** button to jump back. While the turn waits on a subagent (`spawn`), a bar under the reply names it and offers **Send to background** (an icon button; its tooltip and accessible name say what it does): the turn carries on without it, and when it is done the chat carries on by itself with its result, if the turn has ended and the chat is open (a `[Background] … finished` message), else at the chat's next turn. **Attachments**: the paperclip beside the mode button, a file dropped anywhere on the chat, or a pasted file (a screenshot) puts it on the composer as a chip -- its type's icon, or a small thumbnail for an image (a video or audio file gets an icon, never a player), its name, size and type, and remove; a text paste over 1,500 characters becomes a chip too. A text file (by its type or extension, checked against its first 8 KB for NUL bytes and invalid UTF-8) of up to 256 KB is sent inline, as `Attached file: <name>` and its contents in a fence longer than any run of backticks inside them. Anything else -- an image, a video, a PDF, an archive, a text file too big to inline -- is never read as text: it is uploaded (`POST /v1/uploads`, with a progress bar on its chip) into the workspace at `uploads/<chat>/<name>` and the message says `Attached file: uploads/<chat>/<name> (<type>, <size>) -- saved in the workspace at that path`, so the agent reaches it with its file and shell tools. Send waits for uploads still running; a failed one (over 64 MB, say) keeps the message back, its chip saying why, until it is removed. The transcript never shows a file's body: a turn's files are cards (name, lines or type, size) above what was typed, **View** opens a text file's contents and **Download** fetches an uploaded one, and a reloaded chat reads the same blocks back out of the stored turn and draws the same cards. Editing a turn puts its files back on the composer. A chat that opened with files is titled by what was typed, or by the files' names. The desktop's chats attach files the same way (one copy of the logic, `src/pkg/gateway/chat-attach.js`, written into both pages by `scripts/gen-chat-attach.py`). |
| **Background** | The background jobs of every chat (`/v1/background`), under Running and Finished, each with a status chip, its elapsed time and the chat it belongs to; the tab button carries the running count. A job opens beside the list: a subagent's transcript drawn like the chat (its tool calls as the chat's tool cards), or a command's output and exit code. **Stop** cancels a running job; a finished subagent has a message box for a follow-up. A `spawn` its turn is waiting on is listed **in its turn**, with **Send to background**. The list refreshes every 2 s while the tab is open and the page is visible; otherwise only the count is updated (every 5 s while something runs, 15 s when nothing does, and after each chat turn). On a phone the open job takes the whole tab. Scheduled skills stay on the Cron tab. |
| **Memory** | What the agent keeps between chats, under three tabs with counts. **Notes**: the Markdown files in `workspace/memory/`, newest first, with size and modified time ("5 d ago", the exact time on hover) and a footer with the count and total size; open one to read it with its size and age in the header, Markdown rendered with **Source** for the text, and **Copy**. The search box runs the index the `memory_search` tool uses (`/v1/memory/search`) and lists the matching notes with a snippet, the matched words marked; **Clear** or Escape goes back to the list. **Facts**: the distilled facts (`/v1/memory/facts`) with their kind, scope, id, event date and expiry, a note when distillation is off (facts then neither collect nor reach the prompt) linking to Settings › Memory & knowledge, **Remember** to add one, a button per fact to forget it, and **Export .md**. **Search setup**: semantic search and reranking, with the model downloads. Empty, loading and error states throughout; names, snippets and facts are drawn as text. **Refresh** reloads, and so does coming back to the tab. At phone width the list sits above the open note. |
| **KB** | The knowledge base ([knowledgebase.md](./knowledgebase.md)): a line on what it is, then a strip of documents, chunks and sources from `GET /v1/kb`, and whether search is keyword (BM25) or hybrid. **Search** runs `GET /v1/kb/search`: each hit shows its rank, the document, its chunk, its score as a share of the best hit's (raw score on hover), its folder, and the snippet with the matched words marked. **Documents** has an upload bar (text, Markdown, source or PDF, up to 30 MB, into `workspace/kb-files`, indexed on upload; a name already there asks before it is replaced), then a row per document with its name inside its source, chunks and modified time (`GET /v1/kb` now lists the first 500 `documents` with `path`, `root`, `chunks` and `mtime`). **Sources** lists the folders the index watches; `pasclaw kb add` and `pasclaw kb remove` change them. Names, paths and snippets are drawn as text. Empty, loading and error states; at phone width the strip goes two by two. |
| **Files** | Browse the workspace (and the launch directory, or anywhere the sandbox lets you read). A breadcrumb that starts at **Workspace**, then folders and files, folders first and by name, with size and modified time ("3 d ago", the exact time on hover); secret files (`config.json`, `.env`, TLS keys) stay hidden. Open a file to read it with line numbers, its folder and size in the header, **Copy** and **Download**; Markdown renders, with **Source** for the text. Files are read up to 256 KB: a larger one says it shows only the first 256 KB, and a binary one says so and opens as a paged hex dump. Arrow keys move through the list, Enter opens, Backspace goes up. At phone width the folder sits above the file. |
| **MCP** | The MCP servers in `mcp_servers`, with a line on what they are and a link to Settings › MCP servers. **Add server** (in the header and the empty state) opens a form in the tab: name, transport (Command with its arguments, or URL), environment variables as name and write-only value rows (a saved value is never shown and is kept while its field is left empty; a `${VAR}` marker shows as typed), enabled, and tool exposure, checked inline (a name is required, unique in any case and made of letters, digits, `-` and `_`; a command or URL is required). **Start from the directory** lists the pasclaw.dev MCP directory (`GET /v1/mcp/directory`), and **Use** reads the server's record (`GET /v1/mcp/directory/<slug>`) and fills the form, a token as a `${VAR}` marker. Under the servers, **Directory** lists the directory's servers with where the list came from ("17 servers from pasclaw.dev, read 5 min ago", or that it couldn't be read and which list is shown), a search box (every word in the name, summary, category or tags), and per server its transport, **View** (its page on the site) and **Add** (the form filled from its record), or **Added** when one of that name is configured; **Refresh** reads the directory again rather than the gateway's copy. A started server's row has **Refresh tools** (`POST /v1/mcp/refresh`), which connects it again and lists its tools afresh. Each row has **Edit** (the same form) and **Remove** (asks first). A save sends `config.json` back through `PUT /v1/config` with only `mcp_servers` changed; a server added or turned on connects at once, and a line under the header says which servers connected and which wait for a restart. A strip counts the servers ready, connecting and failed, and their tools. Each server is a row: its name, a pill for its state (Ready, Connecting, Failed, Disabled, or Not connected when this gateway never started it), **Restart to apply** when the saved entry differs from the running one (with a note: changed, turned off, or removed but still running), stdio or HTTP, its command line (a URL server's header is not shown), the protocol revision it negotiated and how (`server/discover` or `initialize`), the name and version the server reported, its tool count, and a collapsible list of its tools with their descriptions (from `GET /v1/mcp/tools`). A failed connect shows its error in a red box. A server that failed for want of an OAuth sign-in shows **Needs sign-in** (not counted as failed) and a box with **Sign in**, which opens its login page in a new tab; while that sign-in waits, **Open the sign-in page** and, under **Browser on another computer?**, a field for the address the sign-in ended on. **Add server** with a URL opens that tab as you click it, and sends it to the login page when the first connect asks for one (it closes otherwise). With no servers, an empty state with **Add a server** and a button to Settings. Names, commands, tool names and errors are drawn as text. While a server is connecting, or a sign-in waits, the tab checks again every 3 s; **Refresh** reloads it. |
| **Cron** | The scheduled jobs (`/v1/cron`), a row each: id, enabled or disabled, the schedule in mono with a plain reading for simple expressions (`*/5 * * * *` reads "Every 5 minutes"; anything it cannot read exactly shows the expression alone), the skill it runs and the channel it posts to (not the channel's URL), its arguments clipped to two lines with **Show all**, and the last run as a relative time with the exact time on hover. Read-only: a link opens Settings › Scheduling to edit. The list loads when the tab opens and on **Refresh**. |
| **Skills** | The skills in `workspace/skills/` (`/v1/skills`), with a line on what a skill is and a link to Settings › Tools & sandbox. Skills the agent wrote and staged for approval come first, each with the `SKILL.md` it would save, **Approve** and **Reject**. Then a row per installed skill: its name, its kind (Knowledge, Prompt or Shell) as a pill, where it was installed from and whether its files still match the install record when ClawHub recorded one, the description clipped to two lines with **Show all**, and **Details** (the file, source, install time and archive digest). A filter shows with six or more skills. **Remove** and **Reject** ask in the row before they delete anything. **Add a skill** searches the pasclaw.dev and ClawHub catalog, with Install on each result, or installs by name (`owner/repo`, `clawhub:slug`, `hub:slug`). Installs, removals and approvals take effect when the gateway restarts. Names, descriptions and `SKILL.md` text are drawn as text. |
| **Workflow** | Saved workflows ([workflows.md](./workflows.md)): a line on what a workflow is and that each is also the tool `wf_<id>`. Workflows the agent staged for approval come first (`GET /v1/workflows/pending`), each with every step and its arguments, **Approve** and **Reject**. Then a row per saved workflow (`GET /v1/workflows`): its name, the tool it is served as, its description, its step count, **Run**, **Open** and **Delete** (asks first). Opening one shows the editor: a bar with the name, whether it has unsaved changes, and the toolbar (choose and add a step, **Fit**, **Run**, **Save**, delete); its description, inputs, output folder, outputs and loop behind a disclosure; the canvas, where steps are cards with a type label (LLM, Model, MCP, Tool) that drag by their head and connect by dragging from a step's right dot (a connection is removed by clicking it; double-clicking the canvas adds a step there); and the selected step's settings beside it: its id, a provider, model and prompt form for an LLM step, a model search for a Replicate step, and for any other tool a form built from its input schema (`GET /v1/mcp/tools` for MCP tools, `GET /v1/tools` for built-in ones; a Replicate model's inputs use the same form). The form has one field per property: text, or a textarea for long text and prompts; a number; a checkbox; a select for an `enum`; a list editor for an array of scalars; a fieldset for a nested object, and JSON for anything deeper. Required properties are marked, the description is the hint and the default the placeholder. A field holding a `{{template}}` is text whatever its type and is saved as typed (a checkbox or a select has a button to type one). The arguments as JSON stay behind a toggle and follow the form both ways; invalid JSON shows its error there and leaves the form as it was; a tool with no schema has the JSON alone. **Run** saves first if there are changes, asks for the inputs and runs it (`POST /v1/workflows/<id>/run`): each step shows as running, then as done or failed, and the run lists the workflow's outputs, then each step's output; a failed run names the step, and the steps after it read Didn't run. What a run produced is shown, not just printed: a step's result read as JSON is pretty-printed with collapsible sections, a Replicate prediction gets a line with its status, model and `metrics.predict_time` above it, and text goes through the chat's markdown renderer. Media in a result (a string that is an http(s) URL, the `output`, `url`, `image(s)`, `video` and `audio` fields first, then any other string or array, and `data:` URIs) is found by extension (png, jpg, jpeg, webp, gif, avif; mp4, webm, mov; mp3, wav, ogg, m4a, flac), or by the field's name when the URL has none, and drawn as `<img>`, `<video controls>` or `<audio controls>`. A step's card and the Outputs box get a thumbnail; an image or video opens large in a lightbox (Esc closes it) with a link to the original. Clicking the Outputs box shows each output's name and value; clicking a step shows its last result in its settings. Only http(s) and `data:` image, video and audio URLs are used, set through DOM properties with `referrerpolicy="no-referrer"`; anything else, `javascript:` included, stays text. The route answers once the whole run is over, so there is no per-step progress before that. Leaving the editor or the tab with unsaved changes asks first. Empty, loading, error and workflows-off states. Names, step ids, prompts and output are drawn as text. At phone width everything stacks and the canvas scrolls inside itself. |
| **Logs** | Live tail of `/v1/logs` (SSE from the gateway's in-process ring buffer of the last 1000 lines). A status pill says Live, Paused, Reconnecting or Disconnected. Level chips (Error, Warn, Info, Debug) with counts and a text filter narrow the view; each line is its time, a level pill and the message, in mono and wrapped. The route has no timestamps, so the time is when the page received a line, and lines replayed from the buffer on connect have none. **Pause** holds new lines until **Resume**; the view follows new lines only while you are at the bottom, with a **Latest** button otherwise. **Copy** and **Download** take the lines shown; **Clear** empties the view only. It holds at most 2000 lines. A dropped stream reconnects on its own and adds only the lines written meanwhile; a refused one shows an error with **Retry now**. Lines are drawn as text. |
| **Settings** | An editor for `config.json`, in sections (Models & providers, Agent, Tools & sandbox, Memory & knowledge, MCP servers, Gateway & security, Channels, Scheduling, Diagnostics, Backup & transfer, Advanced) with a search over names, keys and descriptions. Each setting shows its name, a line on what it does and its config key, with a switch, a select, a number with its unit or a list editor. Every model field (the default model, each provider card's, the fallback rows, the model tiers, the router's easy model, the advisor's, a subagent's) is a picker: the caret or the down arrow opens the models of the provider that field belongs to (from `/v1/providers/<name>/models`, with display names where the provider gives them and a **Refresh**), typing filters them, and any model id can still be typed in; providers, MCP servers, channels, cron jobs, subagents and skills are cards. An MCP server's card is the MCP tab's form (transport, environment variables as rows, the same inline checks), its **Remove** asks first, and after a save the servers that connected now and those that wait for a restart are named. Secrets are write-only: a field says whether a value is saved, and left empty keeps it. A bar along the bottom counts unsaved changes and holds **Save** and **Discard**; invalid values are refused inline, and leaving the tab with unsaved changes asks first. After a save, the changes that wait for a restart are listed at the top of the tab. A key the page does not describe is shown under **Other** and saved as it came. **Edit as JSON** edits the whole file, checked before it is saved. **Run setup** opens the setup wizard (below). **Backup & transfer** holds the backups (back up now, download, upload, restore, delete; see [Backup](./backup.md#from-the-apps)) and workspace export and import. **Diagnostics** has **Check this install**, `pasclaw doctor`'s checks with a Pass / Warn / Fail badge each. |
| **Stats** | Totals from `/v1/stats`, every 10 s while the tab is open, with the time of the last refresh and a refresh button. A strip of input and output tokens, turns, tool calls and sessions; a panel of cache read and created tokens, bytes saved by truncating tool output and cache keep-alive requests since the gateway started; then tokens by provider and by model, largest first, each with its share. With nothing counted an empty state stands in for the tables; with `stats_collection_enabled` off a banner says so and links to Settings › Diagnostics. **Reset totals** asks in the page first, then puts every counter back to zero; conversations are kept. |
| **Checkpoints** | The open chat's file snapshots (`GET /v1/checkpoints`, scoped by `X-PasClaw-Session`; with no chat open, the workspace's own timeline; see [checkpoints.md](./checkpoints.md)). A line on what a checkpoint is and how Undo, Redo and Restore relate, the chat it is for and the backend (zpaq, or legacy with no redo). Then a row per turn that changed files, newest first: the turn, its file count, each file marked Added or Changed with its path relative to the folder they share (five, then **Show all**), when it was taken as a relative time with the exact time on hover, and **Restore**, which asks first and then rewinds the workspace to before that turn (`POST /v1/checkpoints/undo?n=N`). **Undo** and **Redo** in the header rewind or put back one turn, like the chat header's; a note says which files each action restored. There is no diff: the route lists paths only. Empty, checkpoints-off (with a link to Settings › Agent), loading and error states. Paths are drawn as text. |
| **Relay** | Workers that run models on their own hardware and pull this gateway's requests ([providers-relay.md](./providers-relay.md)). A line says whether a provider of kind `relay` is configured and is the default, with a link to Settings when none is. Below it the queue (workers online, queued, in flight, completed, failed) and a row per connected worker: its models as chips, online or stale, the requests it took and when it was last seen (`/v1/relay/status`, every 3 s while the tab is open and the page is visible). **Add a worker** holds the gateway URL and the masked relay worker token once, then snippets for `pasclaw relay`, Python and Replicate with Copy buttons (the token stays a placeholder in them until **Reveal**), and a worker that runs in the browser tab with WebGPU. |
| **Vault** | The pasclaw.dev Code Vault: open-source Object Pascal libraries, components and samples, searched through the gateway (`GET /v1/vault?q=`, an entry from `GET /v1/vault/<slug>`; read-only public listings, no secrets). A line on what it is and how the agent uses it, with a pill for whether the agent's `vault_search` / `vault_get` tools are on (`vault_tools_enabled`) and a link to Settings › Tools. Before a search an empty state offers a few queries; then a row per result (name, category, version, summary, repository) beside the open entry: its facts (repository, homepage, license, Delphi versions, package manager, tags, views), the install snippet with **Copy**, the description as markdown, and **Build with this**, which opens Chat with the library attached. An entry pasclaw.dev has flagged says so; a blocked one says so and has no **Build with this**. No matches, a failed search (with **Try again**) and a missing entry each have their own state. Every field is drawn as text and only http(s) URLs become links. At phone width an open entry replaces the list until **Results**. |

### The chat list

The column on the left of the Chat tab is the list of chats, with three things above it.

- **Search.** The box at the top filters the list as you type, by title; from two characters on it also searches what was said (`GET /v1/sessions/search`), and chats found only by their content come under **In messages** with the line that matched best, and how many of the chat's messages matched when it is more than one ("40×"). A line under the box counts what is shown ("2 of 9 chats · 1 more in messages"); nothing found says so, with a **Clear search** button. `/` (outside a text field) and Ctrl/Cmd+K put the keyboard in the box, the arrow keys move through the results, Esc clears it and a second Esc goes back to the message box. The shortcuts below are put away while a search is on, so the results sit under the box.
- **Shortcuts.** **Plugins** opens the MCP tab (the servers that give the agent more tools), **Scheduled jobs** opens the Cron tab and shows how many jobs are switched on, and **Projects** opens the project picker beside the chat, with the four projects last worked on listed under it and an **All N projects** link. The block folds on its header and stays folded (`pasclaw.sideNav`, `pasclaw.sideNavProjects` in the browser's storage). A shortcut whose tab this gateway does not show is left out.
- **Pinned chats.** The pin on a row (shown on hover, on keyboard focus, and always on a touch screen) keeps the chat in a **Pinned** group above the rest, which come under **Recent**. Pinned chats are in the order they were pinned, the latest first: an order that does not move when a chat gets a new message. The pin is the gateway's (`pinned_at` on the session, see [below](#v1sessionsid--the-live-transcript-and-the-record)), so it is the same in every browser, in Studio and in the Desktop, and each workspace has its own.

### Setup

The web UI's `pasclaw onboard`, a step at a time. It opens by itself when no provider is usable and setup was never done (`GET /v1/onboarding`: a fresh Docker or web-only start), and from `/onboard` and **Settings › Run setup**. Finishing it records setup as done in `config.json` (`"onboarding": {"done_at", "by": "web"}`), as `pasclaw onboard` does with `"by": "cli"`: the CLI, the web desktop, Studio and the FireMonkey desktop read the same record, so setup done in any of them is not offered again on its own in the others; a set-up gateway with no usable provider gets a note pointing at `/onboard` instead. `/?setup=<client>` is the wizard alone, for a client that shows it as a page: the web desktop's Setup window, which it tells through `postMessage` when it is closed or Start chatting is pressed, and the FireMonkey desktop's, a web view with no page around it, where those are a navigation to `/?setup=<client>&closed=close|chat` that the window watches for (the page then says to close the window if nothing does). Steps, each saved by its **Save & continue** (**Back** and **Skip** save nothing; closing keeps what is saved):

1. **Provider** — the catalog's providers; the key (a saved one is kept when the field is left empty) or, for a local server (Ollama, LM Studio, vLLM), its URL. Saved as the default provider; it works at once.
2. **Model** — the provider's own list (`/v1/providers/<name>/models`), or any id typed; and an optional cheaper second model, of the same provider or another, for simple turns (the auto-router) and as the fallback when the main one is rate-limited. The second model is picked from a list too: the same provider's (a smaller tier of the family picked first -- a flash-lite, mini, haiku), or a different provider's when it is set up already; a provider whose key is typed on this step has no list yet, so its id is typed, prefilled with its default. **Another model…** types one in either list. Skipped for a relay, whose worker says the model.
3. **Profile** — the profiles from `/v1/profiles`: **stock** first, marked Recommended (PasClaw's defaults, the ones its benchmark runs settled on; the same as no profile), then `baseline`, `low-token`, `security`, `max-build`, `all-on`, `relay-build`, `guided` and your own, each with what it sets; or **Customize each setting**, which takes the profile out and adds a step for the loop-shaping and tool switches. `config.json` wins over a profile, so when it sets one of the picked profile's settings its own way the step says which, and clears them so the profile's apply (on by default).
4. **MCP servers** — the pasclaw.dev directory's servers, to add; one with a key reads it from a `${VAR}` named in the summary, one that signs in does so from the MCP tab. Whether MCP tools wait behind `tool_search`.
5. **Memory** — semantic memory search and reranking (`/v1/memory/provision`, which starts the model downloads), distilling facts, and documents to upload to the knowledge base.
6. **Voice** — reading replies aloud: the engine (automatic, which is the Darian voice built in, or one chosen: Replicate, Gemini, OpenAI, a downloaded voice, a Wyoming server, Windows voices, beeps, off), a Replicate API key, the voice, and **Save and test the voice**, which plays a sentence. And dictation: the speech-to-text engine (automatic, Whisper on this machine, Replicate, off) and the Whisper model, with **Download this model**. See [Reading aloud](#reading-aloud) and [Dictation](#dictation).
7. **Safety** — where commands run (and the Docker image), restricting the file tools to the workspace, edit checkpoints, usage counters, the heartbeat and its interval.
8. **Done** — what was saved, and what waits for the gateway's next start (the profile and the settings outside the provider, model, router and MCP servers).

Every setting is shown as it is in effect — `config.json`'s own value, else the profile's, else the default — and written only when changed, so one left alone stays with the profile. Under a profile, a setting turned back to PasClaw's default can't be held by `config.json` (a key at its default is left out of the file), so the profile's value stays; the summary says when that happened.

### Reading aloud

Each reply in the Chat tab has a **speak** button (beside copy and regenerate); it plays the reply and becomes **stop** while it plays. To have every reply read out when it finishes, pick **Read aloud** in the message box's reply-audio menu (the speaker button after Attach, which also holds Off and the [reply sounds](./sounds.md) Tones and Droid): only what the reply said after its tool lines is read. The FireMonkey desktop's chat windows and Studio's chat have a **Speak** button beside Send, which reads the last reply. All of them call `POST /v1/tts`, so one setting decides the voice for every client.

There are two voice engines:

- **Replicate**: [MiniMax Speech 2.8 Turbo](https://replicate.com/minimax/speech-2.8-turbo). Needs a Replicate API key; the text read aloud is sent to Replicate.
- **Windows**: the voices built into Windows ("Microsoft David", "Microsoft Zira", and any a language pack added), when PasClaw itself runs on Windows. No key, nothing downloaded, nothing sent anywhere; the reply is spoken into a WAV file on the PasClaw machine. A PasClaw on Linux, macOS or in Docker has no such voices.

```json
"tts": {
  "engine": "",
  "voice": "Wise_Woman",
  "replicate_api_key": "r8_...",
  "windows_voice": ""
}
```

- `engine`: empty is automatic: the [Darian voice built in](#the-voice-built-in-darian), which runs on the PasClaw machine on any operating system and sends nothing anywhere. Every other engine -- `replicate`, `gemini`, `openai`, `sherpa`, `wyoming`, `windows`, `beeps` -- speaks only when it is chosen, and `off` never speaks. A key, a provider, a downloaded voice or a Wyoming address alone does not change what Automatic uses. A chosen engine never falls back to another. Only a PasClaw built without Darian looks further on Automatic: a Wyoming server whose address is set, a downloaded voice, the Windows voices, then the Gemini provider, the OpenAI provider and a Replicate key.
- In setup's Voice step (and Studio's), saving a Replicate key, a Replicate model or voice, or choosing the Replicate MCP server, while the engine is still Automatic chooses `replicate`; so does `POST /v1/tts/config` with a new `replicate_api_key`, `replicate_via: "mcp"`, a `replicate_model` or a `voice` (or `wyoming`, or `sherpa_voice`, for those engines) and no `engine`. A request that names an engine, `auto` included, is saved as it says.
- `windows_voice`: an installed Windows voice's name, as `GET /v1/tts` lists them in `windows_voices`. Empty, or a name that is not installed, uses the first one Windows lists.
- `replicate_api_key`: a secret like a provider's key (masked in `GET /v1/config`, kept when the masked value is sent back). Without it, `REPLICATE_API_TOKEN` from the gateway's environment is used. The Replicate MCP server's sign-in is separate and is not used for this.
- `voice`: a MiniMax voice id (`Wise_Woman`, `Deep_Voice_Man`, `Calm_Woman`, `Friendly_Person`, ...; `GET /v1/tts` lists the built-in ones). A cloned voice's id works too.
- `replicate_base_url`: only for a proxy; `REPLICATE_API_BASE` does the same.

Set it in setup's **Voice** step, in **Settings › Voice** (the web UI's, or Studio's, which has the same choices), or with `POST /v1/tts/config`; each takes effect without a restart. **With nothing set up the buttons still work:** Automatic is the [Darian voice built in](#the-voice-built-in-darian). Where no engine can speak at all (one chosen and not set up, say Replicate with no key), each client reads with a voice of its own. `POST /v1/tts` then answers 503 with `"setup": true` and `"text"`, the reply as it would have been spoken, and: the web UI reads it with the browser's built-in speech synthesiser; the FireMonkey desktop and Studio, on Windows, read it with that computer's own Windows voices. Each says once that this is the stand-in voice and where the better ones are. Only where there is no voice at all (a browser without speech synthesis, a desktop not on Windows) does the button say "no voice", and then setup opens on its **Voice** step by itself, saying what is missing. An engine set to **Off** is a choice, not a gap: the 503 then carries neither `"setup"` nor `"text"`, so no client reads the reply with a voice of its own or opens setup (the same for dictation). `/voice` in the chat box opens that step any time; `/?setup=<client>&step=voice` is the same for a client that hosts the wizard.

With the Replicate engine, what is read aloud is sent to Replicate and each reading is billed to that Replicate account; with Windows voices nothing leaves the machine. Nothing is sent until a speak button is pressed: replies are not read automatically.

### Dictation

The message box has a **Dictate** button (the microphone icon left of Voice and Send; it turns red while recording): press it, speak, press it again, and the words are added to the box. The page records plain audio and sends it as a 16 kHz WAV file to `POST /v1/stt`; nothing is recorded until the button is pressed and the recording is not kept. Browsers only allow the microphone on `https` or on `localhost`. Dictation has no stand-in engine: with no Whisper model downloaded and no Replicate key, `POST /v1/stt` answers 503 with `"setup": true`, and the client opens setup's Voice step (the web UI and the FireMonkey desktop in place; Studio offers to open it in the browser), where **Download this model** is one click. The FireMonkey desktop's chat windows and Studio's chat have a **Mic** button beside Attach that records through the system microphone and uses the same route, so they have no such limit.

Two engines:

- **Whisper, on the PasClaw machine.** OpenAI's Whisper run inside PasClaw itself (`PasClaw.Whisper`): the spectrogram, the decoding loop and the vocabulary are Pascal, and the two networks run on the ONNX Runtime PasClaw already uses for memory search. No whisper.cpp, no Python, no separate service, and the audio does not leave the machine. It needs a model, downloaded once from Hugging Face (`onnx-community/whisper-*`) into `cache/localvector/models/whisper-<name>/`:

  | Model | Languages | Download |
  |---|---|---|
  | `tiny.en` | English | about 150 MB |
  | `base.en` (the default) | English | about 290 MB |
  | `small.en` | English | about 970 MB |
  | `tiny`, `base`, `small` | many | the same sizes |
  | `turbo` (large-v3-turbo, quantized) | many | about 1 GB |

  Any folder in that layout works, so another export can be put there by hand. A model downloaded but never picked is used anyway.
- **Replicate.** [`vaibhavs10/incredibly-fast-whisper`](https://replicate.com/vaibhavs10/incredibly-fast-whisper) (Whisper large-v3 on a GPU), with the same Replicate API key reading aloud uses. The recording is sent to Replicate and billed to that account.

```json
"stt": { "engine": "", "model": "base.en", "language": "" }
```

`engine` empty is automatic: Whisper here when its model is downloaded and the runtime loads, else Replicate when there is a key, else off. Set it in setup's **Voice** step (which also downloads the model), in **Settings › Voice** (the web UI's, or Studio's), or with `POST /v1/stt/config`.

How the local engine decodes: greedily, without timestamps. A recording over 30 seconds goes to the model in stretches cut at pauses (the quietest tenth of a second in the last third of each 30 seconds), so a cut does not fall inside a word. The decoder keeps what it worked out between words (the merged decoder export, `decoder_model_merged.onnx`), so each new word costs one small step; a model folder downloaded before that, with `decoder_model.onnx` alone, still works, the slower way, until the model is downloaded again. On four CPU cores an 11-second clip takes about half a second with `tiny.en`, under a second with `base.en` and about 3.5 seconds with `turbo`.

### Voice conversation

The **Voice** button in the message box (the waveform icon just left of Send) starts a hands-free conversation: speak, pause, and what you said is sent as a message; the reply is read aloud; then it listens again. Press the button again to end it; while a reply is being read, a press stops the reading and listens. The button is an icon, so its colour says what it is doing -- listening in the accent colour, pulsing; hearing you in green; writing it down or thinking in amber; speaking in the accent -- and its tooltip says it in words.

When it is turned on (`tts.live`: `on`) and there is a Gemini key, the button holds a [live voice conversation](#live-voice-conversation) instead; what follows is the normal one, which works with every engine and is the one that runs PasClaw's tools.

- The page keeps the microphone open and decides by loudness when you started and stopped speaking: a pause of about a second ends a message. Nothing leaves the page until then.
- The words go through the same routes as the buttons: `POST /v1/stt` writes down what was said, the chat answers, `POST /v1/tts` reads it. So it uses whichever engines setup chose, and with none for speech it reads with the browser's own voice.
- A long reply is read paragraph by paragraph, each fetched while the one before plays, so the first sound does not wait for the whole reply.
- While a reply is read the microphone is not listened to: the speaker would be heard as speech. There is no wake word.
- With `tts.engine` set to `beeps` the reply is not read in words: it is answered with beeping [reply sounds](sounds.md) -- a tone for what it means, then a short chatter. No key and no download.

### Live voice conversation

When PasClaw has a Gemini provider with a key, the **Voice** button holds the conversation with one of Gemini's speech-to-speech models over Google's [Live API](https://aistudio.google.com/docs/live-api) instead: the microphone is streamed to the model and its spoken answer streamed back. There is no writing down, thinking and reading aloud one after the other, so an answer starts at once, and speaking over an answer stops it. The button says Connecting, then Listening, Hearing you and Speaking as before; a press while it speaks stops the answer, a press otherwise ends the conversation.

**It is talk only.** The live model is not PasClaw's agent: it has none of PasClaw's tools, files, memory or skills, does not see the earlier turns of the chat, and is told to say so when asked for something that needs them. The normal voice conversation above is what runs tools. Turn live conversation off in **Settings › Voice** (`"tts": {"live": "off"}`) to always get that one.

**This was written from Google's documentation and has only been run against a stand-in server that speaks the documented protocol (`make test-webui-voice-live-e2e`). It has never been run against Google.** When a live session cannot start (no token, the connection refused, a model name Google does not know), the page says why above the message box and holds the normal voice conversation instead.

How it works:

- `GET /v1/tts` gains `"live": {"available", "reason", "model"}`. `available` is true with a Gemini key when `tts.live` is `on`.
- `POST /v1/voice/live` (no body) asks Google for an [ephemeral token](https://aistudio.google.com/docs/live-api/ephemeral-tokens) (`POST <base>/v1beta/auth_tokens`, the key in `x-goog-api-key`) and answers `{"token", "url", "setup", "model", "voice", "input_rate": 16000, "output_rate": 24000}`. The token opens one session, has to be used within a minute, and its session takes messages for 30 minutes (Google's defaults). The whole session setup is locked into the token: the model, the voice, the instruction, both transcriptions, and no tools. A page holding the token cannot change any of that.
- The browser, not the gateway, then opens the WebSocket `url` with `?access_token=<token>` and exchanges the Live API's JSON messages with Google: 16 kHz 16-bit PCM from the microphone in `realtimeInput.audio`, 24 kHz PCM back in `serverContent.modelTurn`, `interrupted` when it was spoken over. **The Gemini key stays on the PasClaw machine**; the browser only ever holds the token. The audio does not pass through the gateway, so the machine the browser runs on must be able to reach `generativelanguage.googleapis.com`.
- The gateway's HTTP server has no WebSocket support and PasClaw has no WebSocket client, which is why the gateway hands out a token rather than relaying the audio. Ephemeral tokens are what Google documents for a browser talking to the Live API.
- What was said and what was answered arrive as transcriptions (`inputTranscription`, `outputTranscription`) and become ordinary user and assistant turns of the open chat, saved in its session the way typed turns are (`POST`/`PUT /v1/sessions`). An answer that was cut short is saved as far as it got. They are the model's transcriptions, so they can differ a little from what was heard.
- The address comes from the Gemini provider's `api_base` (Google's when it is empty), with `http` turned into `ws`.

| `tts` field | |
|---|---|
| `live` | empty: off, the normal voice conversation. `on`: live conversation when there is a Gemini key. |
| `live_model` | the Live API model; empty is `gemini-live-1`, the model Google's Live API guide uses in its WebSocket examples. It has to be one that works with `BidiGenerateContent`. |
| `gemini_voice` | the voice, shared with the `gemini` reading-aloud engine (`Kore` unless set). |

Not in this version: tools in a live conversation, the chat's earlier turns as context for the live model, resuming a session after its 30 minutes (press Voice again), and live conversation in the FireMonkey desktop or Studio. Use headphones or a device with echo cancellation: the microphone stays open while the answer plays, and an answer heard by the microphone interrupts itself.

To try it with a real key: add a Gemini provider with its key (setup, or `providers` in `config.json`), start `pasclaw gateway`, open the web UI on `localhost` or over https (browsers allow the microphone nowhere else), check that `GET /v1/tts` says `"live": {"available": true, ...}`, press **Voice**, allow the microphone, and speak. If the button goes from Connecting to Listening with a notice above the message box, the notice says what Google answered; a wrong model name is set right with `tts.live_model`.

### When nothing listens yet

With no speech-to-text engine at all, `GET /v1/stt` carries `"suggest"`: the one download that makes dictation work (`{"name":"tiny.en","title":"Whisper tiny.en","mb":150}`; also flat, as `suggest_name`, `suggest_title`, `suggest_mb`). Clients ask before fetching it. The web UI shows a card above the message box (**Download**, **Other options** for setup's Voice step, **Not now**), follows the download there, and then writes down the recording it kept. The FireMonkey desktop and Studio ask in a dialog, start the download and say in the chat or the status line when the Mic button works.

### Voices from a provider you already use, and speech servers

**`gemini`** and **`openai`** read aloud with the API key PasClaw already has for that model provider, so a PasClaw set up with Gemini or OpenAI speaks with nothing more to enter. They speak when chosen; Automatic is the Darian voice, and only on a PasClaw built without it do they come in, after a Wyoming server, a downloaded voice and the Windows voices, and before a Replicate key.

| Engine | What it calls | Defaults | Key |
|---|---|---|---|
| `gemini` | Gemini's speech models: `generateContent` with the audio modality | model `gemini-3.8-flash-tts`, voice `Kore` (30 voices) | the first Gemini provider's |
| `openai` | `POST <base>/audio/speech` | model `gpt-4o-mini-tts`, voice `alloy` | the OpenAI provider's (kind `openai` at `api.openai.com`) |

Another OpenAI-compatible provider (Groq, a local server for chat) is not assumed to speak. `tts.openai_base_url` points the `openai` engine at any server with that route instead, which is how self-hosted voices that need a GPU are reached: Chatterbox, Qwen3-TTS and Kokoro servers all offer it. Such a server's own key, model and voice go in `tts.openai_api_key`, `tts.openai_model` and `tts.openai_voice`.

Dictation has **`gemini`** too: the recording is handed to a Gemini model (`gemini-flash-lite-latest` unless `stt.gemini_model` names another) with the instruction to write down what is said. On Automatic it is the last resort, after a local model, a Wyoming server and a Replicate key. There is no `openai` dictation engine yet.

Replicate is reached with an API key or, with none, through the **Replicate MCP server** when one is connected and signed in (its `create_predictions` and `get_predictions` tools); `tts.replicate_via` (`"key"`, `"mcp"`, empty for automatic) says which, and `GET /v1/tts` reports `replicate_mcp` and a `key_source` of `mcp:replicate`. Dictation on Replicate follows the same choice. What `POST /v1/tts` spoke is kept in memory for 30 minutes, so the same text with the same voice and engine is answered at once.

On Replicate, `tts.replicate_model` chooses between MiniMax Speech (the default) and **Qwen3-TTS** (`"qwen3-tts"`: nine speakers, ten languages); `tts.voice` is then one of that model's voices.

```json
"tts": { "engine": "openai", "openai_base_url": "http://192.168.1.30:8004/v1", "openai_model": "chatterbox", "openai_voice": "narrator" }
```

### Engines on your own computer, and Wyoming servers

Two engines each for reading aloud and for dictation need no cloud key.

**`sherpa`** runs [sherpa-onnx](https://github.com/k2-fsa/sherpa-onnx) models on the PasClaw machine. Nothing ships with PasClaw; setup's **Voice** step downloads what you pick, once, into `<home>/cache/sherpa-onnx/`:

| | Download | Size | Notes |
|---|---|---|---|
| Reading aloud | Kokoro | 150 MB | 28 English voices in one model (`kokoro:af_heart`, `kokoro:bm_george`, ...); the most natural here; a few seconds per reply |
| Reading aloud | Piper: Amy, Lessac, Ryan | 70 MB each | US English (`piper:amy`, ...); about a second per reply |
| Dictation | Parakeet TDT 0.6B v3 | 660 MB | 25 European languages, punctuation; handles long recordings |
| Dictation | Moonshine tiny, base | 120, 280 MB | English; smallest and fastest; long recordings are cut at pauses into stretches of at most 25 seconds |

The first download also fetches sherpa-onnx's two command-line programs and their onnxruntime library (about 50 MB) from the sherpa-onnx wheels on PyPI; the version is fixed in PasClaw and each file's SHA-256 is checked. There are builds for Linux x64 and arm64 (glibc), Windows x64 and macOS. `POST /v1/tts/model {"name"}` and `POST /v1/stt/model {"name"}` start a download; its progress is under `"sherpa"` in `GET /v1/tts` and `GET /v1/stt`. A downloaded voice reads aloud when `sherpa` is chosen (setup's Voice step chooses it when you pick the voice there); Automatic stays the Darian voice. For dictation, Automatic uses a downloaded Parakeet or Moonshine model when there is no Whisper model.

PasClaw does not link sherpa-onnx: it runs those programs as helpers, one run per request. That keeps their onnxruntime apart from the one PasClaw loads for Whisper and memory, and a helper that fails takes nothing with it; the cost is that the model is loaded for each request.

Kokoro and Piper turn words into sounds by looking them up in a pronunciation lexicon, and say nothing for what is not in it. So PasClaw first makes the text sayable: numbers are written out (`37`, `2.5`, `1,234`, `$15`, `50%`, `3rd`, `2026`, `9:30`); a word the lexicon lacks is broken where its capitals say (PasClaw) or into words it has (gridrocket), and what is still unknown is spelled (JSON); marks between words are said or dropped (`README.md` is "readme dot M D"). They are English voices.

**`wyoming`** talks to a [Wyoming](https://github.com/rhasspy/wyoming) server you run, for example `wyoming-piper` (port 10200) or `wyoming-faster-whisper` (port 10300): set `tts.wyoming` or `stt.wyoming` to its `host:port` (`tcp://host:port` works too). In setup, **Check** asks the server what it offers and lists its voices; `POST /v1/voice/wyoming {"address","kind"}` (`kind` is `tts` or `asr`) is that question. For reading aloud, choose `wyoming` (setup does when you pick the server there); Automatic stays the Darian voice. For dictation, Automatic uses a server whose address is set when there is no Whisper model.

```json
"tts": { "engine": "sherpa", "sherpa_voice": "kokoro:af_heart" },
"stt": { "engine": "wyoming", "wyoming": "192.168.1.20:10300" }
```

### The voice built in: Darian

**`darian`** is a small English voice that is part of PasClaw: a Pascal port (`PasClaw.TTS.Darian`) of [Darian](https://github.com/AustinAWay/Darian-Voice) by Austin Way. No key, nothing to download, nothing sent anywhere, no GPU, and the same on every operating system PasClaw builds for: the weights and the pronunciation dictionary are compiled into the binary (`src/pkg/providers/darian.res`, about 1.1 MB), so it speaks on a fresh install. Three voices, as Darian has them:

| `tts.darian_voice` | Parameters | Speed here (one core of a 2.3 GHz Xeon) | Whisper's word error rate on ten Harvard sentences (`base.en` / `tiny.en`) |
|---|---|---|---|
| `clear` (the default) | 756,399 | 23 to 31x real time | 3.8% / 6.3% |
| `nano` | 161,543 | 45 to 50x | |
| `pico` | 93,087 | about 57x | 1.3% / 8.8% |

Each includes the 31,580 parameters of the letter-to-sound model that pronounces words the dictionary does not have. A voice is loaded on first use (a few tens of milliseconds) and kept; every request has its own buffers, so requests run side by side. It writes a 24 kHz mono WAV. Numbers, money, times, ordinals, years, initials (`CPU`, `U.S.A.`) and titles (`Dr.`) are made into words by the port itself. It is English only: text that is mostly in another script is refused with a 400 that says so, rather than spelled out as nonsense.

It is what **Automatic** uses, ahead of everything else, because it is built in and local: a Replicate key, a Gemini or OpenAI provider, a downloaded Kokoro or Piper voice, a Wyoming server or the Windows voices are used only when that engine is chosen. So the speak buttons read aloud from the start, on any operating system, with nothing sent anywhere.

```json
"tts": { "engine": "darian", "darian_voice": "pico" }
```

The weights are Darian's own files (`src/pkg/providers/darian/`: `pico.bin`, `nano.bin`, `clear.bin`, `compact.lex`, `english.lex`), MIT licensed like the code (`LICENSE` there); the dictionary's entries come from CMUdict, whose licence (`CMUDICT-LICENSE`) is kept with them. `make darian-res` rebuilds the resource from them. `make test-darian` checks the port (the parameter counts above, the dictionary, the same speech for the same seed, a sane WAV, no clipping, the speed); `make test-darian-wer` has PasClaw's own Whisper transcribe the voices and holds the word error rate under 25% (it needs a Whisper model under `PASCLAW_HOME`; `DARIAN_WER_DOWNLOAD=1` downloads one, `DARIAN_WER_MODEL` picks it).

## OpenAI-compatible client

```python
from openai import OpenAI

client = OpenAI(base_url="http://127.0.0.1:8088/v1", api_key="sk-pasclaw")
response = client.chat.completions.create(
    model="claude-opus-4-7",
    messages=[{"role": "user", "content": "hello"}],
)
print(response.choices[0].message.content)
```

The `api_key` is ignored — PasClaw uses its configured provider keys, not the one the client sends. Use any string. Streaming:

```python
stream = client.chat.completions.create(
    model="claude-opus-4-7",
    messages=[{"role": "user", "content": "hello"}],
    stream=True,
)
for chunk in stream:
    print(chunk.choices[0].delta.content or "", end="", flush=True)
```

## Curl examples

```sh
curl http://127.0.0.1:8088/v1/health
curl http://127.0.0.1:8088/v1/tools

curl http://127.0.0.1:8088/v1/chat \
  -H 'Content-Type: application/json' \
  -d '{"message":"hello"}'

curl http://127.0.0.1:8088/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","messages":[{"role":"user","content":"hello"}]}'

curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":"hello"}'
```

Streaming with `stream: true`:

```sh
curl -N http://127.0.0.1:8088/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","messages":[{"role":"user","content":"hi"}],"stream":true}'
```

## `/v1/chat/completions` with `stream: true` — tool transcript

The tool loop executes server-side and each tool call is surfaced to the client as a visible content delta in a Claude-Code-style transcript — the tool name with its key argument, then a short result summary on the next line:

```
⏺ fs_read(README.md)
  ⎿ 312 lines, 12044 bytes — ¶README.md#a1b2
⏺ shell_exec(ls -la)
  ⎿ exit=0
```

Tools PasClaw ships surface their most meaningful argument rather than their arguments:

| Tool | Shown as |
|---|---|
| `fs_read` / `fs_write` / `fs_list` / `append_file` | the path |
| `fs_grep` / `find_files` | the pattern, and the path when given |
| `fs_edit_hashline` / `apply_patch` | the path, read out of the patch header when needed |
| `shell_exec` | the command |
| `desktop` | the actions in order — `desktop(tile, open_app notes)` |
| `todo_write` | the shape of the checklist — `3 step(s), 1 done` |
| `project` / `task` | the action and what it names — `task(update expenses/T0003)`, `project(app packing-list)` |
| `memory_search` / `kb_search` / `web_search` / `session_search` / `tool_search` | the query |
| `web_fetch` / `memory_fetch` | the URL |
| `execute_code` | the language and the size — the code *is* the argument |
| `tool_output_get` | the handle |

MCP and other unknown tools fall back to a compact one-line dump of the raw arguments, which is the right answer for a tool this formatter has never seen. The full argument and result text also go to SSE comment lines (`: tool_call ...` / `: tool_result ...`) for consumers that log structured activity, and to the server debug log when `--debug` is set. Formatter: `src/pkg/gateway/PasClaw.Gateway.ToolView.pas` (unit-tested via `make test-toolview`).

### Thinking between tool calls

What the model thinks in each round of the tool loop is sent as SSE comment lines of its own, which OpenAI clients skip like the others:

```
: pasclaw-thinking {"round":1,"first":true,"text":"I should read the file "}
: pasclaw-thinking {"round":1,"first":false,"text":"before I change it."}
⏺ read_file(notes.txt)
  ⎿ 12 lines, 240 bytes
: pasclaw-thinking {"round":2,"first":true,"text":"Now the edit."}
```

`round` is the loop's round the thinking belongs to (1-based), `first` marks that round's first piece, `text` is the piece. A round's thinking comes before its tool calls, and the last round's before the answer. It is never a content delta: thinking is not the reply.

A piece with `"first": true` for a round a client already holds thinking for **starts that round over**: drop what was shown for it and show this piece instead. It happens when a round's stream thought out loud and then failed (an overloaded provider), or said nothing, and a retry or a fallback is asked: the gateway sends `{"round":N,"first":true,"text":""}` at once, so the failed attempt's thinking is taken back, and then the answering attempt's thinking, if it has any, as the round's first piece. Only the answering attempt's thinking is stored.

With a thinking level set (`"thinking"` in `config.json`, or a `"thinking": "off" | "low" | "medium" | "high" | "default"` field in the request, which wins for that turn) the provider is asked for thinking and each round's request is streamed, so the pieces arrive as they are written. With the default level the provider is called exactly as before, and whatever thinking its response still carries arrives as one piece once the round has answered. The mapping to each provider's parameters is in [Providers → Thinking](./providers.md#thinking).

Each round's thinking is also stored with the session (below), so a client can draw it again after a reload.

#### Showing thinking in the chat

The web UI draws each round's thinking as a **Thinking** card before the tool card it led to, and the last round's before the answer, live while it streams and again after a reload. The toolbar's thinking button (beside the tools toggle) cycles three states, and its sign changes with each: **Hidden** (no cards, and no live thinking), **Shown** (each card closed, its first line as a one-line preview) and **Expanded** (every card open, the one still streaming too). Expanded is the default. The tooltip and the screen-reader name say the state and what a click does (`Thinking: expanded — click to hide`); Enter and Space work on it like a click. The choice is kept in the browser (`pasclaw.thinking.v2`); the old on/off setting (`pasclaw.thinking.v1`) is read once and moved: off becomes Hidden, on the default. A card you open or close by hand stays that way while the turn streams and when it ends, until you change the state, which then sets every card; tool cards keep a hand-toggled state the same way. An open card is capped at 26rem with its own scroll, the live one following the end while you have not scrolled it up.

The card's text is rendered as markdown with the reply's renderer (headings, lists, emphasis, inline code, code blocks, tables, links), which escapes every character before it adds any markup of its own, so HTML or a `<script>` in what the model thought is shown as text and never run. Links in thinking do not become the reply's sources. While a round streams, an unclosed code block runs to the end as code until its fence arrives. The preview line of a closed card is plain text: markers (`#`, `-`, `>`, `**`, backticks, `[text](url)`) are taken off.

Studio's chat toolbar has the same button after **Tools**, with the same three signs and hints, kept in `studio.ini` (`[chat] thinking=hidden|shown|expanded`, expanded when not set). Hidden draws no Thinking card and leaves the live thinking off the status line; Shown draws the card closed, headed by the thought's last line; Expanded opens it. Studio draws the thought's markdown as formatted text (the reader its Memory tab uses for notes: headings without their marks, bullets, links as text and address, code indented) in a native text box, so nothing in it is interpreted as markup. Thinking cards follow this button, no longer the Tools toggle. The FMX desktop app and the web desktop do not show the model's thinking (their chat shows a "Thinking…" status while a turn runs), so they have no such button.

#### Thinking level in the chat

The web UI's message box has a **thinking level** button right after the model picker: three bars and the level in words (`Medium`), the bars alone when the box is narrow. One click (or Tab to it and Enter; arrow keys move in the menu) opens **As in Settings**, **Default**, **Off**, **Low**, **Medium**, **High**. A pick is this chat's level from the next message on, sent as `"thinking"` in the request; **As in Settings** sends nothing, so the chat follows `"thinking"` in `config.json`, and the button then shows that level in the muted colour. A chat's own level shows in the accent colour, and the tooltip says which of the two it is. `/think` cycles through the levels and `/think high` (or `off`, `low`, `medium`, `default`, `settings`) sets one.

It is the same value as **Parameters → Thinking**: one field of the chat's parameters (`pasclaw.params.v1` in the browser), shown in two places, so a change in either shows in the other and is kept per chat across a reload. The level Settings holds is read again when Settings is saved in the page, when the Chat tab is shown, when the button is pressed or takes the keyboard focus, and when the page is looked at again (window focus, at most once in two seconds), so a level saved in another tab or by another client shows without a reload.

**Models that take no level.** `GET /v1/models` says, per model, whether the gateway has a thinking parameter for it: `"thinking": false` when the provider's table has none for that model (so every level would send the same request), `true` when it has one. With such a model picked, the button is dimmed, its tooltip and a line under Parameters → Thinking say that a level changes nothing with that model, and the menu does not open; the chat's level is kept for the next model. The answer comes from the same tables the request is built from ([Providers → Thinking](./providers.md#thinking)), not from asking the provider: a server that refuses a parameter the table sends is still found out at the first request, as before. The field is left out, and the button stays usable, where the gateway cannot know: a relay provider (the worker's own provider maps the level) and any model while the auto-router is on (the router picks the model per turn).

## `/v1/chat/completions` with `session_context` — server-held conversations

By default `/v1/chat/completions` is stateless in the OpenAI sense: the caller ships the whole `messages[]` array every turn and the gateway answers it. That is the right contract for third-party tooling, and it is unchanged.

A client that would rather let PasClaw hold the conversation — the way the CLI and the TUI already do — names a session and asks for it:

```sh
curl http://127.0.0.1:8088/v1/chat/completions \
  -H 'Content-Type: application/json' \
  -H 'X-PasClaw-Session: my-conversation' \
  -d '{"model":"claude-opus-4-7",
       "session_context": true,
       "session_title": "Notes with Claude",
       "messages":[{"role":"user","content":"and what about the second one?"}]}'
```

With `session_context: true` the gateway loads `my-conversation` from the session store, appends the request's `messages[]` to it, runs the turn against the whole thing, and files the result back. So each request carries only what is new.

| Field | Meaning |
|---|---|
| `session_context` | Boolean, default `false`. Prepend the stored transcript to `messages[]`. Requires a session id (`X-PasClaw-Session`, or the `user` field). |
| `session_title` | Names the session the first time it is written. Later turns do not rename it. Without it a session is titled after the route that created it. |
| `session_rewind` | `{"from": "<text>", "count": n}`, for a turn that replaces earlier ones (Regenerate, Retry, Edit): the client dropped its last `n` user turns, the first of which said `from`, and `messages[]` carries the replacement. Before loading, the gateway cuts its stored copy back to just before that user message, so the model sees the question once rather than the old question and answer and then the question again. It cuts only when the `n`-th user message from the end of the stored copy reads `from` (surrounding space ignored); otherwise nothing is cut -- a retried turn that failed before it was stored has nothing to drop. The web UI sends it on project conversations, worked out at each send from the questions on screen and the ones the gateway holds (known after a finished turn, read from the stored transcript after a failed or stopped one), so a replacement whose request failed is still one on Retry. |

Details worth knowing:

- **Stored `system` turns are dropped on load.** The system prompt is composed fresh per request (workspace context, memory, AGENTS rules, mode); a stored copy replayed mid-transcript would be stale and would argue with the live one. Tool calls and tool results are kept — the model needs its own results to make sense of what it did.
- **Compaction sticks.** The stored transcript is the compacted one, so the loop's compaction is no longer undone by a client re-sending the long copy. What compaction drops is carried forward as a working-state block (recently edited files, last shell command, last tool error) appended to the system prompt, the same block the TUI injects.
- **The session is a real session.** `pasclaw resume <id>`, `pasclaw learn` and the Library window all see it, because it is the same store every other surface writes.

The desktop uses this for both its project chats (`desktop-<project>`) and its shell (`desktop-shell`).
## Conversations linked to projects

A conversation that builds an app is **linked** to its project. In session `S`, when the agent

- runs `project` with action `create` or `app`, or
- writes a file under `projects/<p>/app/` with the file tools (`write_file`, `append_file`, `edit_file`, `apply_patch`, `web_fetch`'s `save_to`),

the gateway records `S` → `p` (the newest link wins) in the session's meta (`"project"` in `<id>.json`, written by the turn's own save; the running gateway answers with it at once). The conversation of a tool call is the turn's `X-PasClaw-Session`.

| Where | What |
|---|---|
| `GET /v1/sessions`, `GET /v1/sessions/<id>`, the `PUT` answers | `"project": "<p>"` -- the link, else `<p>` for the desktop's own `desktop-<p>`; absent when neither names a project that exists |
| `GET /v1/desktop/events` | `{"type":"session-project","project":p,"session":S}` when `S` is newly linked; `{"type":"app-updated","project":p,"session":S}` whenever the app's files changed that way (`session` is `""` for a turn with no session) |

The web UI's App pane follows both: it appears when the open chat is linked and reloads on `app-updated`; the desktop reloads an open window of that app on `app-updated` too. The web UI subscribes with `GET /v1/desktop/events?passive=1`: it gets every event, but it is not a desktop -- it has no client id, so a desktop command never names it as the screen that runs its side effects, and it is not counted when the gateway decides whether anyone can answer a permission question.

## A client's computer: `computer_request`

PasClaw Studio's **Let PasClaw use this computer** (Settings › Tools & safety › This computer) offers the computer Studio runs on to the `screen_*` tools, so an agent whose gateway runs elsewhere works the person's own screen ([Computer use](./computer-use.md#from-studio-on-your-own-computer)). On the wire:

| Route / event | What |
|---|---|
| `GET /v1/desktop/events?passive=1&computer=look\|act&computer_name=<name>` | Subscribe as a reader that offers its computer: `look` for screenshots and the window list, `act` for the mouse and keyboard as well. It is passive (no desktop client id, not counted as a desktop). Its `hello` carries `"computer":"c<N>"`, the id requests name it by. The newest such reader is the one the tools use; while one is connected, `GET /v1/tools` and every request's tool list carry `screen_capture`, `screen_windows`, `screen_read` and `screen_wait` (and, for `act`, `screen_do`, `screen_move`, `screen_click`, `screen_scroll`, `screen_type`, `screen_key`), described as that computer's, whatever `computer_use.enabled` says. |
| event `computer_request` | `{"type":"computer_request","id":"cu-…","client":"c<N>","run":"<turn>","conv":"<session>","tool":"screen_click","do":"capture\|windows\|raise\|move\|click\|scroll\|type\|key\|wait\|read\|batch","args":{…}}`. Points in `args` are the client's **screen** pixels (the gateway has converted the model's image pixels with that conversation's last screenshot of that computer). `args` also carries `quiet_ms`, `takeover_px` (`computer_use.takeover_px`; a client takes 16 when it is left out) and, for a capture or a batch, `max_edge` (`computer_use.max_image_edge`). Only the reader named by `client` acts on it. |
| `do: "capture"` | `args`: nothing for the whole screen; `region` `{x, y, width, height}`; or `window` (an id from its list), whose rectangle the client looks up and cuts to the screen. |
| `do: "wait"` | `args`: `window` or `region` (else the whole screen), `until` (`stable`, `change` or `text`), `stable_ms`, `timeout_ms`, and `text` for `until: "text"`. The client samples its screen and answers when it is done; nothing of the screen is sent. |
| `do: "read"` | `args`: `window` (default: the one in front) or `x`, `y`; `depth`, `max`, `roles` (comma-separated), `find`. |
| `do: "batch"` | `args.steps`: up to 10 objects `{"do": "raise\|move\|click\|scroll\|type\|key\|pause\|wait\|capture", …}` with that verb's own fields; `click`, `scroll`, `type` and `key` may carry `window` (brought to the front first); `pause` has `ms`; `capture` is only the last step. The person is asked **once**, with the whole list. A tool call with `window` or `capture_after` travels as a batch too, so a client from before batches refuses it rather than acting without the window. |
| `POST /v1/desktop/computer/<id>` | The answer: `{"ok":true,…}` with `screen_w`, `screen_h`, `image_w`, `image_h`, `pointer`, `image` (the PNG, Base64) and `shot` (`{x, y, width, height}`: the screen rectangle the picture shows) for a capture, `windows` for a list, `title` for typing; after an action or a raise, `foreground` (`{id, title, x, y, width, height}`: the window in front) and `note` (what was done, in words); for a wait, `note` and `timed_out`; for a read, `nodes` (`[{"d": depth, "r": role, "n": name, "v": value, "x", "y", "w", "h", "f": flags}]`, flags of `d` disabled, `f` focused, `p` password, `c` checked, `s` selected; a password's `v` is never sent, and is dropped if it is) and `nodes_truncated`; for a batch, `batch: true`, `steps_done`, `steps_total`, `stopped`, `stop_why` and `log` (a line for each step that ran, and `NOT DONE: …` for the one that did not), with the picture of a last `capture` step when every step before it was done. `{"ok":false,"refusal":"…"}` (the tool's result) or `{"ok":false,"error":"…"}`. 404 when nothing waits on that id. A picture over 24 MB, one that is not a PNG, or one larger than `max_edge` is refused. |

**Older and newer.** A client from before `wait`, `read` and `batch` answers them `{"ok":false,"error":"this computer does not know how to …"}`; the gateway turns that into "the PasClaw Studio there is an older version". A picture asked for with `window` that comes back without `shot` is from such a client (which ignored `window` and sent the whole screen) and is refused rather than mapped wrongly. The plain verbs are as they were, so an older client goes on working with the plain tools, and a newer client works with an older gateway.

A call waits up to 200 s for the answer (the person may be deciding), and ends at once with "the computer went away" when the reader that was asked disconnects. Requests to a client's computer are made one at a time.

## `/v1/sessions/<id>` — the live transcript and the record

A session on disk is the model's **working context**. When the tool loop compacts — replacing the older half of a conversation with a summary so the next turn fits — every surface writes that result back as the session, so the compacted turns leave the file. That is correct for a resume (replaying them would undo the compaction) and wrong for a reader.

So every message is also appended, once, to `<id>.log.jsonl` beside the session: the **record**. The live file is what the model sees; the record is what the conversation was.

| Request | Answers with |
|---|---|
| `GET /v1/sessions/<id>` | the live transcript — post-compaction, the resume state |
| `GET /v1/sessions/<id>?full=1` | the newest 200 messages of the record, with `total` |
| `GET /v1/sessions/<id>?full=1&limit=N` | the newest `N` |
| `GET /v1/sessions/<id>?full=1&offset=K&limit=N` | `N` messages from index `K` |

```json
{ "id": "desktop-notes", "total": 1603, "offset": 1483, "count": 120, "messages": [ … ] }
```

Windowed because the record grows without bound: the desktop measured 10.4 s and 2.1 MB to paint a 1500-turn conversation in one go, against 94 ms and 369 DOM nodes for a 120-message window. Page backwards by walking `offset` down from `total`; `limit` is capped at 2000.

`?full=1` falls back to the live transcript for a session recorded before the log existed, so old sessions still answer. Deleting a session deletes its record with it.

A message of either answer may carry `thinking`: what the model thought in the round that produced it, before that assistant turn's `tool_calls` or, on the last one, before the answer. It is text for a reader, capped at 12 KB per round (a longer one ends in ` [thinking truncated]`), absent when the model returned none, and never part of `content`. The provider's own reasoning blob (Anthropic's signed thinking blocks) is not included, as `provider_signature` is not.

Either way a message is `role`, `content`, and its tool work: an assistant turn's `tool_calls` (`id`, `name`, `args`, `line`) and a tool turn's `tool_call_id` and `line`. `line` is the one-liner the chat stream showed for that call or result (`⏺ project(app notes)`, `⎿ 2 lines, 25 bytes -- d src`; a result stored as `ERROR: …` reads as a failure), so a reopened chat draws its tool cards from the transcript itself: the web UI rebuilds each reply from its calls and results, with their titles as they streamed and the full arguments and result as the card's body. The `tool_details` array a web UI `PUT` carries is still kept, for turns the page saved as plain text.

### Pinning: `PUT /v1/sessions/<id>/pin`

| Request | Answers with |
|---|---|
| `PUT /v1/sessions/<id>/pin` with `{"pinned":true}` | the session's meta, now with `"pinned_at": <unix seconds>` |
| the same with `{"pinned":false}` | the meta without `pinned_at` |

400 for a body without a boolean `pinned` or an id that is not a session id, 404 for a session that does not exist.

`pinned_at` is on every item of `GET /v1/sessions` that is pinned (absent otherwise), and in the meta of `GET /v1/sessions/<id>` and of an export. The list itself stays newest first; a client draws the pinned ones first, latest pin first. Pinning does not touch `updated_at`, and pinning a pinned chat keeps its first time.

It is not stored in the session file. The pin is `<id>.pin` beside it in `workspace/sessions/`: one small file holding the time, replaced atomically. The session file is rewritten whole by whoever holds the chat (a running turn, compaction, a rename, a terminal in another process), so a pin kept inside it had to rewrite the transcript too, and a save landing in the middle could lose the turn's messages or the pin. Kept apart, pinning never writes a transcript and saving a transcript never writes the pin, in any process, with no lock to hold. An export carries `pinned_at` in its meta and an import writes the pin file again; deleting the chat deletes it; `POST /v1/stats/reset` leaves it. A session file that still has `pinned_at` in its meta (written by a build from before the pin file) is read as pinned and moved over the first time it is loaded. Nothing in PasClaw deletes old chats on its own (`pasclaw maintain` only reads them), so there is no clean-up for a pin to be exempt from; a pinned chat is deleted only when someone deletes it.

### Searching: `GET /v1/sessions/search?q=<text>&k=<n>`

The web UI's chat search over what was said. `{"hits":[{"id","title","msg","role","snippet","matches"}]}`: one hit a chat, its best-matching message, best chat first, from the same index as the [`session_search`](./sessions.md#session-search) tool. `k` is the number of chats (default 20, at most 50), not of messages, so a chat with many matching messages does not use up the limit and hide the others; `matches` is how many of the chat's messages matched (`"matches_more": true` when the count stopped before the index ran out, after 20,000 rows). A build without SQLite answers `{"hits":[],"unavailable":"…"}` and the web UI searches titles only.

## `/v1/background` — background jobs

The jobs the model started with `spawn_background` (a subagent) and `shell_background` (a command), and a `spawn` while its turn waits on it. The gateway runs every chat through one coordinator, so this is every chat's work, not one session's. Scheduled work is not here: `GET /v1/cron` lists it.

`GET /v1/background`:

```json
{"jobs": [{"handle": "bg-3f9a21", "kind": "subagent", "agent": "general-purpose",
           "prompt": "research the frobnicator", "state": "running", "stopping": false,
           "started_at": 1795612345, "finished_at": null, "elapsed_sec": 12,
           "session": "a1b2c3", "result_preview": "", "delivered": false,
           "can_cancel": true, "can_message": false}],
 "running": 1, "history_max": 50, "cron": "/v1/cron"}
```

- Running jobs first, then the rest, newest first within each.
- `state` is `running`, `done`, `failed` or `cancelled`. A cancelled subagent still finishing a model call reads `cancelled` with `stopping: true` and `finished_at: null`.
- A shell job has `command` instead of `prompt`, `agent: "shell"`, and `exit_code` once it has ended. `prompt` and `command` are cut to 200 characters here and whole in the detail; `result_preview` to 300 (the error for a failed job).
- `session` is the chat the job reports to: the `X-PasClaw-Session` of the turn that started it (the web UI's chat id), `""` when that turn named none. A job's result is folded into that session's next turn.
- `delivered`: its result has reached the model, drained into a turn or fetched with `spawn_wait`.
- `continued_from` / `continued_by` link a follow-up and the job it continues; `worktree` names a subagent's git branch when it has one.
- A subagent also has `mode` (`build`, `plan`, `improve` or `space`) and `run` (1, then 2 for its first follow-up, and so on), and once finished `tokens_in` / `tokens_out` for that run. A follow-up is started here by the operator or by the model's `spawn_send`.
- A subagent started as a team member has `persona` (`"software-team/qa"`), and its `agent` reads `"<agent> as <team>/<member>"`; `persona` is `""` otherwise.
- A `_subagent_...` session id is refused by the session routes (404) and as `X-PasClaw-Session` (400); see [Security](security.md).
- This list is what the process holds in memory. Subagent conversations are also [saved to disk](tools.md#saved-subagents), but a restarted gateway does not list them here: a saved subagent appears again once its chat's model reaches it with `spawn_send`, `spawn_status` or `spawn_wait`. The message box here still answers 409 for a running job; only the model's `spawn_send` queues.
- A `spawn` that finished while its turn waited stays in the list as a finished, delivered job (`foreground` false), so it can be opened and followed up. Before, it vanished when its call returned.
- `foreground: true` is a `spawn`, a `shell_exec` command or an `execute_code` script (kind `shell`, agent `execute_code`, its `command` the script) its turn is waiting on, and `can_detach` says it can be sent to the background; `can_kill` says whether stopping it kills its process (false for a command in a container, see [Tools](tools.md#execute_code)). It is listed while it runs; finished in its turn, its result went back as the call's and it leaves the list.
- Finished jobs are kept for history, at most 50 (`history_max`): past that the oldest go, those already delivered before those that were not. Before this the gateway kept every job for its whole life.

`GET /v1/background/<handle>` adds, for a subagent, `messages` — `role`, `content`, `tool_calls` (`id`, `name`, `arguments`, `line`), `tool_call_id`, `name` — plus `result` and `transcript_trimmed`. `line` is the one-liner the chat stream shows for that call or result (`⏺ list_dir(.)`, `⎿ 2 entries`). While the subagent runs, the transcript grows as it works; when it ends it is the loop's own history with the answer appended. A job keeps at most 200 messages and 256 KB: a message is cut at 16 KB, tool arguments over 4 KB are elided (they stay JSON), and past the caps the oldest messages after the task go. For a shell job the detail has `output`, the last 64 KB, live while it runs on the local backend, and `output_truncated`. 404 for an unknown handle.

`POST /v1/background/<handle>/cancel` goes through `spawn_cancel`'s path. 200 with `cancelled: true`, `killed` and `advisory`:

- a shell job on the local backend is killed, with everything it started (`killed: true`); cancelled before its thread has started the command, it never starts (the `message` says so), and it is still `killed: true`;
- a subagent is `advisory: true`: it stops at its next step — before its next model call, or after the tools it is running come back — so a model call already in flight finishes first; the `message` says so. A shell job under the Docker backend is advisory too: nothing here can kill it.

Either way the result is discarded. 409 when the job has already ended, 404 for an unknown handle.

`POST /v1/background/<handle>/message` with `{"text": "..."}` sends a follow-up to a finished subagent. The gateway starts a new background job with the same agent, model, workspace or worktree and chat; its history is the old job's transcript (the bounded copy above) and its prompt is the text, so the subagent picks up where it stopped. 202 `{"handle", "continued_from", "state", "session"}`; the two jobs are linked both ways, and the new one's result reaches the chat's next turn like any job of it, marked as a follow-up. Refused: 409 while the job is still running (or still stopping), 400 for a shell job, an empty `text` or a body that is not JSON, 404 for an unknown handle, 429 when the background-job cap (`background_jobs_max`) is full.

`POST /v1/background/<handle>/detach`, or `POST /v1/background/detach` with `{"session": "<chat id>"}` for whatever that chat's turn is waiting on, sends a running `spawn`, `shell_exec` command or `execute_code` script to the background. The waiting call returns at once, telling the model it is still at work as that job and that its result will come; the turn carries on, and the job runs on as an ordinary background job, its result delivered to the chat. 200 `{"ok": true, "detached": ["bg-…"], "message"}`. 409 with `reason`: `background` when it already is, `finished` when it has ended, `at_cap` when `background_jobs_max` jobs are already running (the turn goes on waiting). 202 `{"ok": true, "pending": true, "detached": [], "reason": "starting", "message"}` when the chat's call has not started its job yet (a `spawn` making its worktree): it goes to the background as soon as it has started, and nothing more needs sending. 404 with `reason` `nothing_waiting` (by chat: its turn waits on no job, for instance the call is still asking permission, has finished, or is a tool that is not a job, such as an MCP tool) or `not_found` (by handle); 400 without a session. In every refusal `error` is a plain sentence a client can show as it is ("It is already in the background (sh-…)."), and `reason` is the word to act on.

**The list and the feed race.** `GET /v1/background` carries `event_seq`: the `seq` of the last event published on `/v1/desktop/events` before the list was taken. A client that keeps wait state from `background_wait` events and also reads the list (on connecting to the feed, since an event sent while it was away is never seen) must not let either overwrite the other: an event whose `seq` is above the list's `event_seq` is newer than the list and stands, whichever arrived first; anything else is replaced by the list. A new connection of the feed starts over (the numbers restart with the gateway). `TBgWaitState` in `PasClaw.Client.Api` implements this for Pascal clients; the web UI and the FireMonkey desktop both read the list on every connection of the feed.

**When to offer it.** A client should offer "send to background" for a chat only while the gateway says that chat's turn waits on a job, not whenever a `spawn` or `shell_exec` call is open: an open call may still be asking permission, may have failed before it started, or may already have been sent. `GET /v1/desktop/events` (also `?passive=1`) carries `{"type":"background_wait","session":S,"handle":H,"kind":"subagent"|"shell","agent":A,"waiting":true|false,"can_kill":bool}`: `waiting: true` when the turn of chat `S` starts waiting on job `H`, `false` when it stops (the job finished, was sent to the background or was stopped). A client that connects late, or without the feed, reads the same from `GET /v1/background`: the jobs with `foreground` true and `state` `running`. The web UI and the FireMonkey desktop follow the feed; Studio asks the list while a turn runs.

**A background script's tool calls.** An `execute_code` script that was sent to the background goes on calling tools (see [tools](tools.md)). Its job carries `tools_on` (true while its calls are served, false for a script whose calls are refused), `tool_call_count`, and on `GET /v1/background/<handle>` `tool_calls`: the last 200 as `{at, name, args, outcome}`, `args` cut to 300 characters, `outcome` one of `ok: N chars`, `refused: …`, `error: …`. A call that needs asking arrives on `/v1/desktop/events` as `permission_request` whose `ask` has `job` (the handle) besides the usual fields, is listed by `GET /v1/permissions` with `job`, and is answered with `POST /v1/permissions/<id>` like any other; `permission_resolved` follows (`nobody` when it timed out or the job stopped). Any reader of the event feed counts as someone to ask, passive ones included; with none, the call is refused at once. `DELETE /v1/sessions/<id>` stops that chat's background scripts.

All six are token-gated like the rest of `/v1/*`. `/tasks` in `pasclaw agent` and the TUI lists the same jobs for that process.

## `/v1/suggest` — the next-prompt guess

When a turn ends, a client can ask for a guess at what the user will type next and show it grey in the empty composer, as Claude Code does; the web UI does (Tab, or Right in the empty box, takes it). The guess is never sent by itself.

```sh
curl -s -X POST http://127.0.0.1:8088/v1/suggest \
  -H 'content-type: application/json' -d '{"session":"<chat id>"}'
# {"suggestion":"run the tests again","context":"recent","messages":1}
```

Body (all optional but the session): `session` (or the `X-PasClaw-Session` header), `context` — `auto` (default: the config's `prompt_suggestions.context`), `recent` or `session` —, `model` (default: the chat's own model, else the default model) and `mode` (as for a chat turn; used by `session` context). It reads the chat as saved, so ask after the turn's stream has ended.

The answer is always 200 with `{"suggestion": string, "context": "recent"|"session"|"", "messages": N}`; `messages` is how many messages the model was sent and `context` what it saw ("" when no model call was made). When `suggestion` is `""` the answer also has `"skipped"`, one of:

| `skipped` | Why |
|---|---|
| `disabled` | `prompt_suggestions.enabled` is false. |
| `no session` | No session, an unsafe id, or a chat that is not saved or is empty. |
| `last message not an assistant reply` | The chat ends in a user message, a tool call or a reply with no text. |
| `model gave nothing` | The provider failed, called a tool, or answered nothing usable. |
| `timeout` | The provider timed out (on the relay: no worker answered in 20 s). |
| `superseded` | A new turn started on the chat while the guess was being made. |

400 for a body that is not JSON or an unknown `context`; 503 with no provider.

**What the model sees.** `recent`: a fixed instruction as the system prompt, then one user message with the user's last `prompt_suggestions.history` messages (each on one line, at most 300 characters) and the last reply (tool lines stripped, its last 3000 characters). `session`: the chat's own request -- the system prompt the last turn started with (kept in memory as the turn begins, not composed again afterwards: the turn's own edits and commands change the working state that composing reads, and a prompt that differs from the turn's misses the cache from its first byte), the same tools, history and turn clocks a turn would send, with the prompt-cache settings -- plus a final user message marked `[next-prompt suggestion request: not part of the conversation]` with the instruction; so a provider's prompt cache serves everything but that last message, and the model sees the whole chat. Either way thinking is off, at most 60 tokens come back, and no tool runs. The answer is cut to its first line, surrounding quotes and a leading `User:`/`You:` come off, it is capped at 160 characters, and an answer with no letter or digit is no guess.

**Auto** picks `session` only when all of these hold: the chat's last turn read from the provider's prompt cache (cache-read tokens above 0), it ended under 5 minutes ago, this gateway holds the system prompt that turn started with (not after a restart), the chat is under `prompt_suggestions.max_session_tokens` (estimated, 4 characters a token) and the provider is not the relay. Otherwise `recent`. An explicit `session` on the relay is also `recent`: a relay worker's model would read the whole chat again.

**No lock.** A guess never holds the chat's turn lock, so a message sent meanwhile runs at once; its turn marks the guess superseded (and drops a relay request for it, queued or taken). A provider call that is already out runs on, and its answer is thrown away.

**Feedback and counts.** `POST /v1/suggest/feedback` with `{"session": id, "accepted": bool}` says whether the chat's last guess was taken; it answers `{"ok":true,"counted":bool}` (`false` when there was no guess waiting, or it was already counted). A new turn with a guess still waiting counts it as not taken. `/v1/stats` carries `prompt_suggestions`: `{"requested","made","accepted","ignored","by_context":{"recent":{…},"session":{…}}}`, the same four counts for each context, since the gateway started or the last `/v1/stats/reset`.

Tests: `make test-suggest` (building the requests, cleaning, the auto choice), `make test-suggest-e2e` (the route against a fake provider and a relay gateway) and `make test-webui-suggest-e2e` (the web UI's ghost text).

## `/v1/context` — the context breakdown

What the next chat turn puts in front of the model, part by part: the web UI's **Context** panel (the ◔ button in the chat toolbar, or `/context`), and the equivalent of Claude Code's `/context`.

Send it the body you would send `/v1/chat/completions` — `model`, `mode`, `messages`, `system`, `no_tools`, `session_context` with `X-PasClaw-Session` — and it assembles that request with the chat route's own code (the same message parsing, stored-turn merge, system-prompt composition, tool list and turn clock) without calling a model. `messages` may be empty: a new chat is all system prompt and tools.

```bash
curl -s -X POST http://127.0.0.1:8088/v1/context \
  -H 'content-type: application/json' \
  -d '{"mode":"build","messages":[{"role":"user","content":"hello"}]}'
```

```json
{
  "model": "claude-sonnet", "mode": "build", "estimate": "chars/4",
  "total_tokens": 5971,
  "window": { "tokens": 80000, "source": "compaction" },
  "free_tokens": 74029,
  "compaction": { "enabled": true, "threshold_tokens": 80000, "counted_tokens": 2252, "remaining_tokens": 77748 },
  "categories": [
    { "id": "system",   "label": "System prompt",  "tokens": 1898 },
    { "id": "memory",   "label": "Memory",         "tokens": 25 },
    { "id": "project",  "label": "Project rules",  "tokens": 112 },
    { "id": "skills",   "label": "Skills",         "tokens": 175 },
    { "id": "tools",    "label": "Built-in tools", "tokens": 3719 },
    { "id": "mcp",      "label": "MCP tools",      "tokens": 0 },
    { "id": "messages", "label": "Messages",       "tokens": 42 }
  ],
  "system":   { "source": "pasclaw", "tokens": 2210, "sections": [ { "id": "identity", "title": "Identity", "group": "system", "tokens": 258 }, … ] },
  "tools":    { "enabled": true, "tokens": 3719, "count": 19, "deferred": 23, "deferred_names": [ … ], "items": [ { "name": "read_file", "server": "", "tokens": 214 }, … ] },
  "messages": { "count": 1, "from_session": 0, "tokens": 42, "by_role": { … }, "largest": [ { "index": 0, "role": "user", "tokens": 42, "preview": "hello" } ] }
}
```

- **Estimates.** Every count is about 4 characters per token, the rule compaction itself uses — right for "which part is big", not your provider's exact bill.
- **Categories** add up to `total_tokens` and come in a fixed order with stable ids. Memory is `MEMORY.md` and the remembered facts; project rules are `AGENTS.md` and the `instructions` files.
- **`window`** is what the total is drawn against: the request's `context_window`, else the config's `context_window`, else what an overflow refusal from this model on the primary provider stated, else that provider's model list (source `"request"` / `"config"` / `"learned"` / `"provider"`; see [Sessions → Compaction](./sessions.md#compaction)), else the compaction threshold (`"compaction"`: the window is unknown, and the web UI says "window unknown, compacts at …"). When the cached list predates windows or the model, the route fetches that provider's list again first (once per run, up to 5 s).
- **`compaction.threshold_tokens`** is the threshold the turn's loop compacts at — the window less its reserve, `compaction.threshold_tokens` when set, `80000` with no window known. The request's own `context_window` is the panel's alone and does not change it.
- **`compaction.counted_tokens`** is the exact number the compaction trigger measures: what the call sends (the system prompt, each message with its tool calls' names and arguments, and the tool definitions), from the same estimators as `total_tokens`. It is the total less this turn's clock on the last user message (sent, not recorded yet; an earlier user message's recorded clock is counted, since it is sent again). So `remaining_tokens` is how far the conversation is from being summarised, and a panel at 100% of the compaction point is one the next turn compacts.
- **A caller's own system message** replaces PasClaw's prompt (as on the chat route): `system.source` is `"caller"` and it is counted as the system prompt, not as a message.
- **`text: true`** adds each section's `text`, so a reader can see what the memory or rules section actually holds.
- Deferred tools (`tools.deferred_names`) send no schema until `tool_search` reveals them; their names cost a few tokens in the prompt's deferred-tools section.

## `/v1/responses` — OpenAI Responses API

Accepts string or message-array `input`:

```sh
# string input
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":"hello"}'

# message-array input
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":[{"role":"user","content":[{"type":"input_text","text":"hello"}]}]}'

# missing or empty input returns invalid_request_error
curl http://127.0.0.1:8088/v1/responses \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","input":""}'
```

Tool passthrough so Codex CLI can drive its own tools. Streaming is intentionally unsupported — Codex CLI doesn't stream on this route.

Server-side `call_id` → `thoughtSignature` cache means stock OpenAI-Responses clients round-trip Gemini 3's signed function calls across turns even when they strip PasClaw's `provider_signature` extension.

## Pictures on the OpenAI routes

A user message can carry pictures, and they reach the model as images, not dropped:

```sh
# /v1/chat/completions: image_url parts ({"url": ...} or a bare string; "detail" is accepted, not forwarded)
curl http://127.0.0.1:8088/v1/chat/completions -H 'Content-Type: application/json' -d '{
  "model":"claude-opus-4-7","messages":[{"role":"user","content":[
    {"type":"text","text":"What is in this picture?"},
    {"type":"image_url","image_url":{"url":"data:image/png;base64,iVBORw0KGgo..."}}]}]}'

# /v1/responses: input_image parts (a data URL or an https URL)
curl http://127.0.0.1:8088/v1/responses -H 'Content-Type: application/json' -d '{
  "model":"claude-opus-4-7","input":[{"role":"user","content":[
    {"type":"input_text","text":"And this one?"},
    {"type":"input_image","image_url":"https://example.com/cat.jpg"}]}]}'
```

- **What is taken:** PNG, JPEG, GIF and WebP, as a base64 `data:` URL or an `https://` URL. The type is read from the bytes (a JPEG labelled `image/png` goes out as `image/jpeg`); a `data:` URL must also name one of the four types. A `content` array's text parts are joined as before. An `input_image` sent as an input item of its own is a user message with that picture.
- **Caps:** 20 MB per picture once decoded and 16 pictures per request by default; `gateway.max_image_bytes` (at most 64 MB) and `gateway.max_images` (at most 100) in config.json change them.
- **https URLs are fetched by the gateway**, not passed on: always through the SSRF guard (a private, loopback, link-local or cloud-metadata address is refused, on the URL and on every redirect, whatever `sandbox.block_private_networks` says), https only, a redirect off https refused, the same caps, 20 s. Every provider then gets the same checked bytes (Gemini and the local OpenAI-compatible servers take no URLs), and the conversation keeps the picture as it was.
- **Refused with a 400**, `{"error":{"message":..., "type":"invalid_request_error"}}`, saying which message and picture: another type (`image/bmp`, SVG), bytes that are not a picture, a malformed data URL (not base64, bad characters, padding inside), over a cap, an `http://`, `file:` or private URL, a fetch that fails, a `file_id` (PasClaw has no Files API), a part of type `image`, and a picture in a message that is not the user's. Nothing goes to the model then.
- **A provider that cannot take pictures:** the relay (its workers take text) answers `400 "this model does not accept images"` before the turn starts. For the other providers PasClaw cannot know whether a model reads pictures, so they are sent and a text-only model's own error comes back (a 502 `provider_error`). See [Providers → Pictures](./providers.md#pictures).
- **Stored as a reference:** each picture is saved once as `<PasClaw home>/chat-images/img-<sha-256>.<ext>`, and the message keeps `"images": [{"mime", "path"}]` in its session file, never base64. With `session_context` the stored pictures go to the model again on later turns. A picture whose file is gone is not sent; the message's text says it is no longer available. Older session files load unchanged. The [maintenance pass](./maintenance.md#what-one-pass-does) removes a picture once no saved conversation names it (live file, `.log.jsonl`, `.orig.json`, subagent, any workspace) and it is older than `maintenance.chat_images_days` (default 1); a picture a kept conversation names is never removed, however old, and a session file that cannot be read or parsed stops the cleanup for that run.
- `/v1/context` reads the text of a `content` array and leaves pictures out (nothing is fetched or saved). The web chat and Studio still attach files through `/v1/uploads` and name them in the message; they do not send image parts.

## `/v1/stats` — operator metrics

Returns a 5-second-cached aggregate of per-session counters when `stats_collection_enabled: true`:

```json
{
  "stats_collection_enabled": true,
  "sessions":               42,
  "input_tokens":           1234567,
  "output_tokens":          234567,
  "cache_read_tokens":      890000,
  "cache_created_tokens":   45000,
  "turns":                  1234,
  "tool_calls":             5678,
  "truncation_bytes_saved": 12345678,
  "prompt_cache_warm_pings": 0,
  "by_provider": [
    { "provider": "anthropic", "tokens": 950000 },
    { "provider": "openai",    "tokens": 519134 }
  ],
  "by_model": [
    { "model": "claude-opus-4-7", "tokens": 950000 }
  ]
}
```

`sessions` counts the saved conversations and endpoint buckets read; a `by_provider` / `by_model` row's `tokens` is input plus output.

Gateway-side stateless API calls (`/v1/chat`, `/v1/chat/completions`, `/v1/responses`) accumulate into per-endpoint synthetic session files (`_gateway_v1_chat.json`, `_gateway_v1_chat_completions.json`, `_gateway_v1_responses.json`) so calls driven through the web UI chat or any other OpenAI/Anthropic-compatible client also show up. Each endpoint gets one bucket regardless of model — `Meta.Model` tracks the most recent request's model. Concurrent gateway requests serialise the bucket update through a single critical section. A request that names a session (`X-PasClaw-Session`, a `session_id` field, or `agent --attach`) is not stateless: its tokens, turns and tool calls are counted in that session's own file, beside its transcript, and no bucket is created for it. (Before, such a turn's transcript went to the session and its counters to a stray `_gateway_v1_chat_completions_<model>-<hash>.json` bucket, so the session's Stats showed nothing.)

### `POST /v1/stats/reset`

Sets every saved counter back to zero. No request body.

```json
{ "ok": true, "sessions_reset": 3, "buckets_removed": 2, "sessions_skipped": 0 }
```

- The gateway's endpoint buckets hold counters only and are deleted; the next request through an endpoint starts its bucket again.
- A conversation keeps everything but its counters: transcript, title, dates and transcript log are untouched. One with nothing counted is not rewritten.
- A conversation with a turn running on the gateway is skipped and counted in `sessions_skipped`; reset again once it is idle.
- `/v1/stats` answers with the new totals at once: the cached answer is dropped.
- A session open in another process (a TUI, say) writes the counters it holds in memory back with its next save.

`prompt_cache_warm_pings` counts since the gateway started and is not reset. The route sits behind the gateway token like the rest of `/v1/*`, and a token-less gateway refuses it from another site's page.

Default off: per-session JSONs of flag-off operators are byte-identical to the pre-feature schema.

## Authentication

Off by default. The gateway runs without a token: the OpenAI-compatible endpoints accept any `api_key` string (it's ignored), and the safety is binding to `127.0.0.1` (loopback only).

With no token, a web page the operator visits still runs on the same machine. The gateway refuses, with 403, the two things only such a page does:

- **an `Origin` from another site.** A page on another site can POST `text/plain` with no CORS preflight, and the gateway reads any body as JSON, so one visit could drive the agent. The browser always says which page sent such a request. An `Origin` is accepted when it is the gateway's own, or a name in `gateway.allowed_hosts`. This also refuses the `--apps-port` origin, so app code cannot call the main API. One exception: a `GET` of an app's own file under its keyed URL, `/apps/<project>/~<key>/...`, with `Origin: null` -- an ES module, an import or a `fetch()` from the app's sandboxed frame, whose origin is opaque -- is not refused for its origin, and is answered with `Access-Control-Allow-Origin: null`. The key is per project and per gateway process, and only `GET /v1/apps/<project>` hands it out, which other sites cannot read; a wrong key is a 404 ([the frame key](desktop.md#the-frame-key)).
- **a `Host` that is a domain name other than `localhost`, `*.localhost` or a name in `gateway.allowed_hosts`.** A page can re-point its own domain at `127.0.0.1` (DNS rebinding) and then be same-origin with the gateway, but its `Host` header still names that domain. An IP address cannot be rebound, so a `Host` that is an IP address (`127.0.0.1`, `0.0.0.0`, a LAN address) is always fine.

Nothing else is checked. CLI tools, SDKs, MCP clients, relay workers and the gateway's own web UI, desktop and app iframes are not affected. `/`, `/desktop`, `/v1/health`, `/v1/version` and `/webhooks/*` are exempt, as from the token. So is the relay surface when it presents the relay token, along with its CORS preflights; without that token, the relay surface also refuses any page but the gateway's own (`Sec-Fetch-Site` other than `same-origin`), so another site or app code cannot drain the job queue with an `<img>`. Browsers send that header only to `localhost`, `127.x` and https addresses, so this covers the default loopback gateway; a token-less gateway reached at `0.0.0.0` or a LAN address is open to its network anyway. To reach a token-less gateway by a domain name, such as a reverse proxy or a LAN name, add it:

```json
"gateway": { "allowed_hosts": ["pasclaw.lan", "proxy.example.com"] }
```

A proxy that rewrites `Host` to `127.0.0.1` works without this, as long as its pages are not cross-site: list its name so its `Origin` is accepted. Refusals are logged as a warning at most once every 10 seconds; the rest go to the debug log.

None of this applies once a token is set: the token is the gate. A client that reaches the port directly can still send any `Host` it likes, so a token-less gateway reachable over the network is open to whoever reaches it. Bind it to `127.0.0.1`, or set a token.

To gate every non-exempt route on a bearer token, set `gateway.token` in `config.json`:

```json
"gateway": {
  "bind_addr": "0.0.0.0",
  "port":      8088,
  "token":     "sk-pasclaw-<your-shared-secret>"
}
```

Or via environment (standard ops-sets-env-at-deploy pattern, mirrors `OTEL_EXPORTER_OTLP_ENDPOINT`):

```sh
PASCLAW_GATEWAY_TOKEN=sk-pasclaw-<secret> pasclaw gateway --addr 0.0.0.0
```

`OPENCLAW_GATEWAY_TOKEN` is honoured as an alias for openclaw-compat — an operator pointing PasClaw at an existing openclaw `.env` file doesn't have to rename anything. `PASCLAW_GATEWAY_TOKEN` wins when both env vars are set.

A third path: reference any env var inline via openclaw-style `${VAR_NAME}` substitution in `config.json` (see [Configuration § `${VAR_NAME}` environment-variable substitution](./configuration.md#var_name-environment-variable-substitution)):

```json
"gateway": { "token": "${MY_CORP_PASCLAW_TOKEN}" }
```

If that variable is not set, the gateway has **no token**: never the marker's own text, which in a published template (`digitalocean/config.template.json` has `"${PASCLAW_GATEWAY_TOKEN}"`) anyone can read. The startup log says `bearer-token auth DISABLED -- gateway.token is ${...} and that env var is not set`.

This pattern persists the resolved value through `SaveConfig`; for env-only secrets that should never end up in `config.json`, prefer the dedicated `PASCLAW_GATEWAY_TOKEN` env path above.

Env overrides config when both are set. An env-only token does **not** leak into `config.json` — any config-mutating command (`pasclaw auth login`, `pasclaw model set`, `pasclaw skills install`, ...) round-trips through `SaveConfig` and `TConfig.ToJSON` emits only the in-config `gateway.token` field, never the env override. The middleware reads the effective value via `PasClaw.Config.GetEffectiveGatewayToken`.

The `/v1/config` route masks `gateway.token` to `•••` for any authenticated caller — same shape `providers[].api_key` and `mcp_servers[].env` already use.

### Calling an authenticated gateway

Header (preferred — doesn't leak through access logs):

```sh
curl http://127.0.0.1:8088/v1/chat/completions \
  -H "Authorization: Bearer sk-pasclaw-<secret>" \
  -H 'Content-Type: application/json' \
  -d '{"model":"claude-opus-4-7","messages":[{"role":"user","content":"hi"}]}'
```

OpenAI SDK — set the same value as `api_key`:

```python
client = OpenAI(base_url="http://127.0.0.1:8088/v1", api_key="sk-pasclaw-<secret>")
```

Query parameter — needed by browser `EventSource` which can't set headers:

```sh
curl 'http://127.0.0.1:8088/v1/logs?token=sk-pasclaw-<secret>'
```

When both are present, the header wins (logs may capture the query string; the header is authoritative).

### Exempt routes

These five route families bypass the bearer check even when `gateway.token` is set:

| Route | Why exempt |
|---|---|
| `GET /` | Web UI HTML. Browsers can't attach a Bearer header on the initial GET; the JS inside attaches the token to subsequent `/v1/*` fetches. |
| `GET /desktop` | Desktop shell HTML — same reason as `/`, and this page hosts the token-entry dialog itself, so returning it as 401 would lock you out of the UI that lets you authenticate. Its `/v1/desktop/*` data routes are **not** exempt. |
| `GET /v1/health` | k8s liveness / readiness probes. A 401 would route the platform's probe into "instance unhealthy" even when the gateway is up. |
| `GET /v1/version` | Build metadata. Frequently scraped; pinning a token wouldn't protect anything sensitive. |
| `/webhooks/<channel>` | LINE / WhatsApp / Slack inbound paths. Upstream channels can't supply the gateway bearer; they carry their own per-channel signature secret instead (`x-line-signature`, `x-hub-signature-256`, etc.). |

### What's gated

Everything else, including `/v1/logs`, `/v1/stats`, `/v1/config`, `/v1/fs`, `/v1/fs/read`, `/mcp`, `/v1/mcp/rpc`. The `/v1/logs` ring buffer leaks per-tool argument bytes; `/v1/config` carries masked API keys + bot tokens; `/v1/fs/read` returns file contents up to 256 KB. Locking these down behind the token is the whole point.

One deliberate exception, scoped to a listener rather than a route: on the `--apps-port` listener, the app surface it exists to serve (`/apps/*`, `/pages/*`, and the per-app `state`/`read`/`action` paths) answers without a bearer. That origin is where model-authored app code runs, and it is designed never to hold the operator token — see [Serving apps from their own origin](desktop.md#serving-apps-from-their-own-origin). Every other route on that listener still 401s. On the main port of a gateway with no apps listener, one narrower exception: a `GET` of an app's file under its keyed URL, `/apps/<project>/~<key>/...`, whose key only `GET /v1/apps/<project>` hands out (behind the token), answers without the bearer and with `Content-Security-Policy: sandbox ...`, so an app frame works on a gateway with a token and one port -- see [the frame key](desktop.md#the-frame-key).

### Identity stamping

Inbound requests reach `RunToolLoop` with `LoopCfg.Identity := MakeIdentity('gateway', '<sub>')` where `<sub>` is:

- `anon` when no token is configured (unauthenticated mode).
- `authed` when a token is configured (the request has already passed the bearer check by the time `LoopCfg` is built).

Operators wanting to require token-auth for any gateway-driven turn can set:

```json
"allow_senders": ["gateway:authed", "telegram:*", "cli:*"]
```

A `gateway:anon` identity would then be dropped at the channel boundary — defence in depth in case the operator accidentally removes the `gateway.token` field without also un-binding from `0.0.0.0`.

### Comparison shape

`gateway.token` comparisons are constant-time so a timing oracle can't enumerate the token byte-by-byte. ASCII byte equality only — the token is whatever string the operator put in config.json (or the env var); there's no scheme-specific validation (no JWT, no signature, no expiry). For higher-assurance auth, terminate TLS + mTLS at a reverse proxy and let PasClaw run loopback-bound; `gateway.token` is for the "shared secret + HTTPS over the LAN" middle case openclaw targets.

### Known limitations

- The embedded web UI passes the token through to every `/v1/*` fetch as `Authorization: Bearer <token>`. The token lives in browser `localStorage` under `pasclaw.gw_token.v1`. On the first 401 (typically the initial `GET /v1/status` after page load) a prompt asks for the token; subsequent calls reuse it. The 🔑 button in the header lets the operator re-set or clear the token without reloading. For SSE endpoints (`/v1/logs`) the token is appended as `?token=<value>` since `EventSource` can't set custom headers — same query-param fallback `PasClaw.Gateway.Auth.CheckGatewayAuth` already accepts. localStorage is acceptable for this single-shared-secret model; higher-assurance auth is the reverse-proxy + mTLS path noted above.
- Token rotation requires a restart (config is read at `pasclaw gateway` startup, not per-request).
- No per-tenant tokens / no JWT — single shared secret. The use case is "PasClaw is the team's shared HTTP agent, every team member has the same secret", not "multi-tenant SaaS".

## Trace correlation

When OpenTelemetry is enabled (`diagnostics.otel.enabled` or `OTEL_EXPORTER_OTLP_ENDPOINT`), every inbound `/v1/*` request is wrapped in an `HTTP <method> <route>` server span. The `traceparent` request header (W3C Trace Context) becomes the parent context, so an upstream caller's trace stays connected to whatever the gateway then does (`openclaw.agent.turn`, `chat <model>`, `execute_tool <name>`). See [Observability](./observability.md).

## Stop / health probing

```sh
curl http://127.0.0.1:8088/v1/health         # 200 OK + JSON
```

Press Ctrl-C, or send SIGTERM or SIGHUP, to stop: one signal is enough. The server tears down all active SSE streams cleanly, removes its run file, stops the processes the agent started (servers left running by `shell_exec` or `shell_background`; see [Security § The agent's processes](./security.md#the-agents-processes-shell_processes)) and stops its channels before exiting, with exit code 0. A stop that cannot finish -- a turn still waiting on its model -- is cut short after 10 s (`PASCLAW_STOP_GRACE_SEC` changes it) with `gateway: still stopping after N s ... exiting now`, so the port is free for the next start. SIGHUP is left alone when the gateway was started with it ignored (`nohup`). A SIGINT / SIGTERM / SIGHUP blocked by the parent that started the gateway is unblocked at start (before, a gateway started from such a parent ignored SIGTERM). With `--telegram` the stop takes effect once the bot's current long-poll returns (up to about 25 s); a second Ctrl-C kills the process at once, on Windows as on Unix.

## Run file and attached terminals

On start the gateway writes `$PASCLAW_HOME/run/gateway.json`:

```json
{"port": 8088, "bind": "127.0.0.1", "pid": 4242,
 "token_hash": "<sha256 hex of gateway.token, or empty>",
 "started_at": "2026-10-17T12:00:00Z", "version": "0.1.9"}
```

and removes it on stop. Readers ignore a file whose pid is no longer alive, so a crash cannot strand them. `pasclaw status` reports it, and `pasclaw agent --attach` / `pasclaw tui --attach` (or `cli.attach: auto|on`) use it to become clients of this gateway instead of running their own loop: one turn per line through `/v1/chat/completions` with `X-PasClaw-Session` and `session_context`, session management through `/v1/sessions`. The token itself is never written; a client uses its own config's `gateway.token` and is warned when the hash differs. See [Commands → `--attach`](./commands.md#--attach-the-terminal-as-a-gateway-client).

## Embedded use

`TPasClawServer` lets you host the same gateway inside your own Delphi/FPC process. See [Embedding in your own app](./embedding.md).

## See also

- [Channels](./channels.md) — chat-channel bots the gateway can run alongside the HTTP surface.
- [Providers](./providers.md) — the server uses the same provider chain as the CLI.
- [Observability](./observability.md) — trace shape and `/v1/stats`.
