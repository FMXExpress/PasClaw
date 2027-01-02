{
  PasClaw.Config - build-time version constants, on-disk config struct,
  and helpers for resolving the PasClaw home directory.
  Mirrors pkg/config in picoclaw.
}
unit PasClaw.Config;

{$IFDEF FPC}{$MODE DELPHI}{$ENDIF}
{$H+}

interface

uses
  SysUtils, Classes,
  PasClaw.Providers.Types,
  PasClaw.Stream.Reliability,
  PasClaw.Permissions,     { TPermRuleArray -- the ordered allow/deny/ask list }
  PasClaw.Config.Guide,    { TGuideConfig -- the "guide" block (guided runs) }
  PasClaw.Shell.Backend;   { TShellBackendKind -- typed enum the
                             ShellBackend field uses. Defining it
                             in the leaf shell unit means
                             PasClaw.Shell.Backend.* impls don't
                             have to use-back into PasClaw.Config. }

const
  (* Single source of truth for the product version is VersionFallback below;
     it gets bumped at release time and both compilers see the same value.
     FPC additionally honors a PASCLAW_VERSION environment variable at
     compile time (used by `make` to inject the short git SHA into
     development builds) -- if set it overrides VersionFallback at runtime;
     if empty the fallback wins. Delphi has no env-var equivalent, so
     Delphi builds always report VersionFallback. *)
  {$IFDEF FPC}
  VersionRaw = {$I %PASCLAW_VERSION%};
  {$ELSE}
  VersionRaw = '';
  {$ENDIF}
  VersionFallback = '0.1.9';

  EnvHome   = 'PASCLAW_HOME';
  EnvConfig = 'PASCLAW_CONFIG';

  (* Default per-tool-result byte cap (TConfig.ToolOutputCap). 24 KB is
     roughly 6K tokens -- generous enough that normal reads/greps pass
     through verbatim, tight enough that one runaway result can't ride in
     history for the rest of the turn (the pre-cap failure shape: a single
     fat read inflating EVERY subsequent request). tool_output_get always
     recovers the full text. 0 disables. *)
  DefaultToolOutputCap = 24576;

  { maintenance.at: when the gateway runs the nightly pass on its own. }
  DefaultMaintenanceAt = '03:00';
  { gateway.max_image_bytes / max_images (TGatewayConfig) -- the same
    values as PasClaw.Providers.MessageImage's defaults }
  DefaultGatewayMaxImageBytes = Int64(20) * 1024 * 1024;
  DefaultGatewayMaxImages     = 16;

type
  TGatewayConfig = record
    LogLevel: string;
    BindAddr: string;
    Port:     Integer;
    { Inbound bearer token gating /v1/* routes. Empty (the default)
      means unauthenticated -- every request reaches its route
      handler with no check. When non-empty, OnCommandGet's auth
      middleware requires `Authorization: Bearer <token>` (or the
      query parameter `?token=<token>`) on every non-exempt route
      and returns 401 otherwise. Exempt routes: `/` (web UI HTML),
      `/v1/health`, `/v1/version`, and every `/webhooks/*` path
      (those carry their own per-channel signature secret).
      Env var $PASCLAW_GATEWAY_TOKEN overrides this at LoadConfig
      time, same precedence shape `OTEL_EXPORTER_OTLP_ENDPOINT`
      uses. Comparisons are constant-time. An env-var marker whose
      variable is not set is no token at all (GetEffectiveGatewayToken),
      never the marker's own text -- that text is public. }
    Token:    string;
    (* With no token, the domain names besides localhost / *.localhost
       that the gateway answers to -- a reverse proxy's name, a machine's
       LAN name; IP addresses are always answered. Another domain name is refused, which is what
       stops a web page reaching a token-less gateway by DNS rebinding;
       a web page under one of these names may also call it. Unused when
       a token is set: the token is the gate. *)
    AllowedHosts: array of string;
    (* gateway.mcp_ask_agent -- offer the ask_agent MCP tool on /mcp (an
       MCP host asks the agent and gets its answer). Default true;
       --no-mcp-ask-agent / --mcp-ask-agent override it per run. Written
       to config.json only when false. *)
    MCPAskAgent: Boolean;
    (* gateway.max_image_bytes / gateway.max_images -- the pictures an
       OpenAI-shaped request (/v1/chat/completions, /v1/responses) may
       carry: decoded bytes per picture (default 20 MB, at most 64 MB)
       and pictures per request (default 16, at most 100). Written to
       config.json only when they differ from the defaults. See
       PasClaw.Providers.MessageImage. *)
    MaxImageBytes: Int64;
    MaxImages:     Integer;
  end;

  (*  TOtelHeader -- one header pair for OTLP exports. The
      OpenTelemetry collector spec uses these for auth (Authorization:
      Bearer ..., x-honeycomb-team, etc). Mirrors openclaw's
      diagnostics.otel.headers shape so a config block copy-pastes. *)
  TOtelHeader = record
    Name:  string;
    Value: string;
  end;

  (*  TOtelDiagnosticsConfig -- OTLP/HTTP traces exporter. Off by
      default; turn on by setting diagnostics.otel.enabled=true and
      a valid endpoint, OR by setting OTEL_EXPORTER_OTLP_ENDPOINT in
      the environment (the standard OTel SDK contract -- the env var
      flips Enabled=true on its own).

      Endpoint
        Collector URL. http://localhost:4318 is the OTel Collector
        default. We append /v1/traces when the path is missing.

      Protocol
        Always "http/json" in this release. Reserved for "http/protobuf"
        once we ship a protobuf encoder.

      ServiceName
        resource.service.name attribute on every span. Defaults to
        "pasclaw" -- override per-deployment to distinguish CLI
        sessions from gateway deployments.

      SampleRate
        Bernoulli sampling on trace start, 0.0..1.0. 1.0 = trace
        every turn, 0.0 = trace nothing (effectively off), 0.1 =
        trace ~10%. Sampling is decided at the root span (agent.turn
        or http.server.request); children inherit the parent's
        decision. Default 1.0.

      Headers
        Extra HTTP headers on every OTLP POST. Typically Authorization,
        x-honeycomb-team, etc. The OTEL_EXPORTER_OTLP_HEADERS env var
        ("k1=v1,k2=v2") overrides this when set.

      Traces / Metrics / Logs
        Reserved booleans. Only Traces is wired in this release;
        Metrics and Logs are a follow-up PR. Defaults: traces=true,
        metrics=false, logs=false. *)
  TOtelDiagnosticsConfig = record
    Enabled:     Boolean;
    Endpoint:    string;
    Protocol:    string;
    ServiceName: string;
    SampleRate:  Double;
    Headers:     array of TOtelHeader;
    Traces:      Boolean;
    Metrics:     Boolean;
    Logs:        Boolean;
  end;

  TDiagnosticsConfig = record
    Otel: TOtelDiagnosticsConfig;
  end;

  (*  TSandboxPolicy - opt-in workspace + shell hardening.

      RestrictToWorkspace
        When True, fs_read / fs_write / fs_list / fs_edit_hashline /
        fs_grep operations refuse paths outside Workspace, and the
        shell tool refuses commands whose absolute-path references
        leave Workspace. AllowReadOutsideWorkspace softens the read
        side (handy for letting an agent pull dependencies from
        /usr/include while still locking down writes).

      Workspace
        Absolute path of the directory the model may operate inside.
        Empty string means "use the current working directory at the
        time tools are configured" -- handy for invoking
        `pasclaw agent` from a project root.

      AllowReadPaths / AllowWritePaths
        Glob-style patterns (NOT full regex, just '*' and '?')
        listing extra paths the model may touch beyond Workspace.
        Picoclaw uses regex; we use globs to avoid pulling in a
        regex dependency and because globs cover the common cases
        (/tmp/*, ~/.cache/agent/*, /usr/share/* ).

      CustomShellDeny
        Substrings appended to the built-in shell denylist. Each
        match is checked case-insensitively against the command
        string. Use this to block project-specific commands the
        built-in list misses.

      ShellDenyEnabled
        Master switch for the shell denylist. Default True. Set
        False only for trusted automation; doing so re-enables
        `sudo`, `rm -rf`, `dd`, `mkfs`, command-substitution,
        `curl | sh`, and every other pattern in the list.

      BlockPrivateNetworks
        When True (default), web_fetch refuses URLs whose host
        resolves to a private / loopback / link-local IPv4
        address. Protects against the cloud-metadata SSRF (e.g.
        169.254.169.254 on AWS / GCP / Azure), against probes
        of internal LAN services (RFC1918 ranges), and against
        localhost service enumeration. See
        PasClaw.Net.SSRF for the full blocklist.
        Flip to False only when you actually need the model to
        reach private addresses (local dev mode, intranet
        scraping) and have weighed the credentials-leak risk.   *)
  { Conversation-history compaction. Field meanings and defaults live
    with the mechanism (PasClaw.Agent.Compact); this record only
    carries the operator's overrides from config.json's "compaction"
    block to the call sites. }
  TCompactionConfig = record
    Enabled:            Boolean;
    ThresholdTokens:    Integer;   { trigger: compact above this estimate;
                                     0 (default) = from the model's window }
    RetainBudgetTokens: Integer;   { retention: recent history kept verbatim }
    KeepRecentTurns:    Integer;   { floor: never keep fewer messages }
    SummaryBudget:      Integer;   { the summariser is told to stay under }
  end;

  (* LLM-guided context pruning -- deletion-based compaction. A strong
     model says which parts of the history no longer matter and they are
     deleted; everything it does not name survives byte for byte. See
     PasClaw.Agent.Prune for the mechanism and its guarantees.

     Off by default: it spends a call to a strong model, which is not a
     cost to impose on anyone who did not ask for it. MinIterations is
     the "not every turn" gate -- above the threshold it would otherwise
     run on every loop iteration, and pruning twice in a row has almost
     nothing left to find. *)
  TPruneConfig = record
    Enabled:            Boolean;
    ThresholdTokens:    Integer;
    ProtectTailTokens:  Integer;
    MinCandidateTokens: Integer;
    PreviewChars:       Integer;
    MinIterations:      Integer;
  end;

  (* Git worktrees (PasClaw.Tools.Worktree). Enabled registers the
     worktree_* tools and lets spawn / spawn_background take a
     `worktree` argument. Directory is where new worktrees go; '' means
     beside the repository in <repo>-worktrees/. *)
  TWorktreeConfig = record
    Enabled:   Boolean;
    Directory: string;
  end;

  (* Terminal behaviour. Attach: should `pasclaw agent` / `pasclaw tui`
     become a client of a running gateway instead of running their own
     loop? 'off' (default) never; 'auto' when <home>/run/gateway.json
     names a live gateway, else local; 'on' always, and an error when
     none is running. --attach on the command line is 'on' for one run.
     See PasClaw.Gateway.RunFile and PasClaw.Cmd.Attach. *)
  TCliConfig = record
    Attach: string;
  end;

  TSandboxPolicy = record
    RestrictToWorkspace:       Boolean;
    AllowReadOutsideWorkspace: Boolean;
    Workspace:                 string;
    AllowReadPaths:            array of string;
    AllowWritePaths:           array of string;
    CustomShellDeny:           array of string;
    (* "protected_paths": globs of files the model's file tools may not
       change -- write_file, append_file, edit_file, apply_patch (delete and
       move included) and every other writer that goes through
       CanWritePath. A pattern with a / matches the path relative to the
       workspace (or the absolute path, when it starts with /); one without
       matches the file name anywhere. * stays inside one folder, ** crosses
       folders, ? is one character. Shell commands are not checked. *)
    ProtectedPaths:            array of string;
    ShellDenyEnabled:          Boolean;
    BlockPrivateNetworks:      Boolean;
  end;

  TProviderConfig = record
    Name:    string;   { e.g. "anthropic", "openai" }
    Kind:    string;   { provider type id }
    APIBase: string;
    APIKey:  string;
    Model:   string;
  end;

  TMCPServer = record
    Name:    string;
    Cmd:     string;
    Args:    string;
    Env:     string;
    Enabled: Boolean;
    (* Code mode: this server's tools are not sent to the model as tool
       schemas at all. The model calls them from an execute_code script
       -- `tool <server>__<name> '<json>'` -- chaining calls and
       filtering results inside the script, so only what matters comes
       back into context. Default from mcp_codemode_default (true). Set
       false to expose the tools the classic way (deferred behind
       tool_search when progressive disclosure is on). *)
    CodeMode: Boolean;
  end;

  THeartbeatConfig = record
    Enabled:       Boolean;
    IntervalMins:  Integer;   { default 30; minimum enforced at runtime to 1 }
    ContentPath:   string;    { default '<home>/workspace/heartbeat.md'; relative
                                paths anchor on $PASCLAW_HOME }
    Channel:       string;    { Named channel from Cfg.Channels to post the result
                                to. Empty = log-only. Matches send_message
                                semantics: operator pre-declares the target so a
                                prompt-injected heartbeat body can't exfiltrate. }
  end;

  (* Shell-backend Docker options. Picks the image / network /
     privileged mode the Docker IShellBackend impl uses. Default
     image is small and universally available; operators can swap
     for pasclaw/runner: once we publish a curated one, or any
     image with the tooling they want preinstalled. *)
  TShellBackendDockerConfig = record
    Image:       string;    { default DefaultDockerShellImage (PasClaw.Shell.Backend) }
    Network:     string;    { 'bridge' (default) | 'host' | 'none' }
    User:        string;    { '' = container default }
    Privileged:  Boolean;
  end;

  TCronEntry = record
    Id:            string;
    Spec:          string;   { cron expression }
    Skill:         string;
    Args:          string;
    Enabled:       Boolean;
    ChannelKind:   string;   { 'discord' | 'slack' | 'teams' | 'webhook' | 'line' | 'whatsapp' | '' }
    ChannelTarget: string;   { webhook URL, LINE userId, WhatsApp phone, etc. }
    (* Which workspace the job fires AS -- its memory, sessions, skills.
       '' = the active workspace at fire time (the pre-tagging behaviour,
       kept for existing entries). New entries are stamped on creation,
       because "runs in whatever world happens to be open" is exactly the
       property the workspace wall exists to remove. *)
    Workspace:     string;
  end;

  TSkillEntry = record
    Name:    string;
    Source:  string;   { builtin | path | url }
    Enabled: Boolean;
  end;

  (* The nightly maintenance pass. The gateway's scheduler runs it on its
     own once a day (Auto, at At local time, or at the first tick after it
     when the machine was asleep then); `pasclaw maintain` runs it by
     hand, and a cron entry naming the reserved skill "@maintain" takes
     the schedule over. The other fields are knobs on what a pass does. *)
  TMaintenanceConfig = record
    (* Run the pass nightly in the gateway without a cron entry. *)
    Auto:               Boolean;
    (* When, as local "HH:MM". A gateway that was down then runs it at
       its first tick after this time, never twice in one day. *)
    At:                 string;
    (* Superseded facts are kept for history; after this many days they
       are deleted. Expired facts are deleted on every pass regardless.
       0 keeps superseded rows forever. *)
    KeepSupersededDays: Integer;
    (* A skill that no session has invoked in this many days is listed
       as unused in the report. It is never removed automatically. *)
    UnusedSkillDays:    Integer;
    (* maintenance.chat_images_days -- a saved chat picture
       (<home>/chat-images) that no saved conversation names is removed
       once it is this many days old. A picture any conversation names is
       never removed, however old. Default 1; at least 1. *)
    ChatImagesDays:     Integer;
    (* Ask the background model for a short critique of the day's
       sessions and write it to memory/reviews/<date>.md. One provider
       call per pass; off by default because it costs money. *)
    Review:             Boolean;
    (* Run `pasclaw backup` at the end of the pass. *)
    Backup:             Boolean;
  end;

  (* `pasclaw backup` -- where the zips go and how many to keep. *)
  (* Held-out verification (PasClaw.Agent.Verify). ScenariosDir holds
     executable checks the agent never sees; after the model's final
     answer the tool loop runs them with the workspace as cwd and feeds
     failures back as one more turn, up to MaxRounds. A relative dir is
     under <home>. '' (default) = off. *)
  TVerificationConfig = record
    ScenariosDir: string;
    MaxRounds:    Integer;
  end;

  (* A decision backend: a model that answers typed questions with
     probabilities (Gemini Decision 1, TypeSafe's Jev, OpenJev). See
     PasClaw.DecisionModels. Kind is "google" or "systemone". Provider names a
     providers[] entry to take api_base and api_key from (a Gemini
     provider for kind google); api_base / api_key here override it. *)
  TDecisionModelBackendConfig = record
    Name, Kind, Provider, APIBase, APIKey, Model: string;
  end;

  (* Which backend a decision point uses ("rerank" -> "gemini-decision").
     Selecting one is not enough on its own: with RequireBench (the
     default) a point uses it only once `pasclaw decide bench` has
     recorded a run where it beat what the point does without it. *)
  TDecisionModelPointConfig = record
    Point, Backend: string;
  end;

  TDecisionModelsConfig = record
    Backends:     array of TDecisionModelBackendConfig;
    Points:       array of TDecisionModelPointConfig;
    RequireBench: Boolean;
  end;

  TBackupConfig = record
    Dir:         string;    { '' = <home>/backups }
    KeepDaily:   Integer;   { default 7 }
    KeepWeekly:  Integer;   { default 4 }
    KeepMonthly: Integer;   { default 6 }
    (* Put the real config.json in the archive, so a restore brings
       every connected API back without re-entering a key. On by
       default: a backup that breaks all your integrations when you
       restore it is not much of a backup. The archive then holds live
       credentials and must be stored like them -- RESTORE.md inside
       says so. False (or `pasclaw backup --redact`) writes
       config.redacted.json instead, for an archive that will sit on a
       shared disk. *)
    IncludeSecrets: Boolean;
  end;

  (* Named outbound channel for the send_message model tool (and,
     prospectively, anything else that wants operator-blessed posting
     targets). The model addresses channels strictly BY NAME -- the
     kind/target stay in config.json under operator control, so a
     prompt-injected model can't exfiltrate to an arbitrary webhook
     URL it made up; it can only post to endpoints the operator
     pre-declared. Kinds mirror `pasclaw post`: discord | slack |
     teams | webhook | line | whatsapp. *)
  TChannelEntry = record
    Name:   string;   { handle the model uses, e.g. "team-alerts" }
    Kind:   string;   { discord | slack | teams | webhook | line | whatsapp }
    Target: string;   { webhook URL / LINE to-id / WhatsApp phone number }
  end;

  (* TSubagentSpec - declaration of a named subagent the parent agent
     can fan out to via the `spawn` tool. Each spec is a focused
     "specialist" -- its own system prompt, an allowlist of tools
     inherited from the parent's registry, an optional model
     override, and an iteration cap. The spawned subagent runs as a
     standalone RunToolLoop call (not a separate TPasClawAgent) so it
     piggybacks on the parent's provider + fallback chain without
     paying the MCP / skill / registry-rebuild cost.

       Name         caller-facing name (lowercase, kebab-case)
       Description  one-line summary surfaced to the parent model
                    in the `spawn` tool's description so it can pick
                    the right specialist
       SystemPrompt the subagent's specialisation prompt -- replaces
                    the parent's prompt for this child turn
       Tools        names of parent-registry tools the subagent is
                    allowed to call. Empty means "no tools" (a
                    prompt-driven specialist). 'spawn' is always
                    excluded -- no nested sub-subagents in v1.
       Model        empty = inherit parent's model. Cross-provider
                    model names go through the fallback chain (same
                    as the parent's loop).
       MaxIter      iteration cap for the subagent's tool loop. 0
                    means default (4). Keep this tight -- the
                    subagent should produce a focused answer, not
                    nest into a long conversation.
       Mode         "mode" in config: build, plan, improve or space --
                    the mode this agent always runs in. '' leaves it to
                    the spawn call (default build). A call may ask for a
                    stricter mode than the pin, never a looser one.
       Report       "report": false in config stores 'off' here: the
                    closing report instruction is not added to this
                    agent's system prompt (it has its own ending). ''
                    = added. Strings, not Booleans, so a spec built on
                    the stack and filled field by field reads as the
                    default instead of as whatever the stack held. *)
  TSubagentSpec = record
    Name:          string;
    Description:   string;
    SystemPrompt:  string;
    Tools:         array of string;
    Model:         string;
    MaxIter:       Integer;
    Mode:          string;
    Report:        string;
    { "team/member": the team member this agent starts as ('' = none).
      See PasClaw.Agent.Subagent.ResolveSpawnPersona. }
    Persona:       string;
  end;
  { Named-type alias for dcc64 strict-array compatibility -- assigning
    Cfg.Subagents into a `TSubagentSpecArray` parameter (which
    PasClaw.Agent.Subagent.RegisterSpawnTool / TSpawnTool.Create take)
    used to E2010 because TConfig.Subagents was declared as an inline
    `array of TSubagentSpec`. Same pattern as TLLMProviderArray
    (PR #104) and TStringArray / TUInt32Array (PR #106). Owning the
    alias here means callers in higher layers pick it up by importing
    PasClaw.Config -- they don't have to re-declare. }
  TSubagentSpecArray = array of TSubagentSpec;

  (* TWebSearchConfig - web_search tool provider selection.
       Provider:   'duckduckgo' (default, no key) | 'brave' | 'tavily' |
                   'searxng'    | 'perplexity'
       APIKey:     fallback if no $PASCLAW_<KIND>_API_KEY env var.
       BaseURL:    instance host for 'searxng' (no default -- must be
                   set since SearXNG is self-hosted). Ignored by the
                   other providers.
       MaxResults: cap on hits per query; the tool caps further at 25
                   so a runaway model arg can't pull megabytes. *)
  TWebSearchConfig = record
    Provider:   string;
    APIKey:     string;
    BaseURL:    string;
    MaxResults: Integer;
  end;

  (* TComputerUseConfig - the agent sees and works the REAL screen
     ("computer_use" in config.json; PasClaw.Tools.ComputerUse).
       Enabled:      off by default. Off, none of the screen_* tools is
                     registered. On alone, it is READ-ONLY: screen_capture
                     and screen_windows (the list), nothing that moves the
                     pointer or presses a key.
       Control:      with Enabled, adds screen_click / screen_move /
                     screen_scroll / screen_type / screen_key and bringing
                     a window to the front. Each action still asks the
                     operator unless a permissions rule or "allow for this
                     session" has answered.
       QuietMs:      after the person moves the pointer, how long it must
                     stay still before the agent acts again.
       MaxImageEdge: a screenshot whose longer side is over this many
                     pixels is scaled down to it (the tools convert
                     coordinates). 0 = never scale.
       TakeoverPx:   how far the pointer has to be from where the agent
                     left it before that is the person taking over (0 to
                     200 pixels; 0 or 1 = any movement at all).
       KeepImages:   how many of a conversation's most recent screenshots
                     are sent with each request (1 to 8); an older one is
                     replaced by a line of text.
       AttachImages: send the screenshot to the model as an image. Off,
                     the result only says where the file is -- for a model
                     that cannot take images.
       Takeover:     the pause when the person moves the mouse or presses
                     a key (on). Off, the agent goes on whatever the
                     person does.
       Pointer:      the agent's own blue pointer and its marks, drawn by
                     the client (Studio, the FMX Desktop) on the computer
                     it offers (on).
       CornerStop:   the emergency stop: the pointer pushed into a corner
                     of a screen and held there stops the agent (on).
                     Esc twice always does.
     The hard floors (PasClaw.Tools.ComputerUse) are not here on purpose:
     no setting lifts them. *)
  TComputerUseConfig = record
    Enabled:      Boolean;
    Control:      Boolean;
    QuietMs:      Integer;
    MaxImageEdge: Integer;
    AttachImages: Boolean;
    TakeoverPx:   Integer;
    KeepImages:   Integer;
    Takeover:     Boolean;
    Pointer:      Boolean;
    CornerStop:   Boolean;
  end;

  (* TTTSConfig - reading replies aloud ("tts" in config.json). One setting
     for every surface; PasClaw.TTS does the speaking.
       Engine:  '' = automatic (replicate when a key is there, else off),
                'replicate' or 'off'.
       Voice:   the voice id; '' = the engine's default.
       ReplicateAPIKey:  a secret, masked on read like a provider's key.
                         '' falls back to $REPLICATE_API_TOKEN.
       ReplicateBaseURL: '' = https://api.replicate.com (or
                         $REPLICATE_API_BASE); set for a proxy. *)
  TTTSConfig = record
    Engine:           string;
    Voice:            string;
    ReplicateAPIKey:  string;
    ReplicateBaseURL: string;
    { the installed Windows voice the "windows" engine speaks with
      ('' = the first one Windows lists) }
    WindowsVoice:     string;
    (* the voice the "sherpa" engine (Kokoro, Piper, on this computer)
       speaks with: kokoro:af_heart, piper:amy, ... ('' = whichever is
       downloaded) *)
    SherpaVoice:      string;
    (* the voice the "darian" engine (built in, PasClaw.TTS.Darian) speaks
       with: clear, nano or pico ('' = clear) *)
    DarianVoice:      string;
    (* a Wyoming text-to-speech server (wyoming-piper and the like):
       host:port, and the voice to ask it for ('' = the server's own) *)
    Wyoming:          string;
    WyomingVoice:     string;
    (* which Replicate model speaks: '' = MiniMax Speech, 'qwen3-tts' =
       Qwen3-TTS (Voice is then one of its speakers) *)
    ReplicateModel:   string;
    ReplicateVia:     string;   { '' automatic | key | mcp (the Replicate MCP sign-in) }
    (* the "gemini" engine: the speech model and voice ('' = PasClaw's
       defaults); the key is the Gemini provider's *)
    GeminiModel:      string;
    GeminiVoice:      string;
    (* live voice conversation in the web UI (Gemini's Live API, with the
       Gemini provider's key and GeminiVoice): Live '' = used when there
       is a key, 'off' = never; LiveModel '' = PasClaw's default *)
    Live:             string;
    LiveModel:        string;
    (* the "openai" engine: POST <base>/audio/speech. With no base it is
       OpenAI itself with the OpenAI provider's key; a base of one's own
       is a self-hosted server, with its key here when it wants one. *)
    OpenAIBaseURL:    string;
    OpenAIAPIKey:     string;
    OpenAIModel:      string;
    OpenAIVoice:      string;
  end;

  (* TSoundsConfig - reply sounds ("sounds" in config.json; PasClaw.Sounds
     makes them): short tones that say what a reply means. Each
     client has its own on/off switch (the web UI's Sounds button, kept per
     browser); these say how it sounds and when, for every client.
       Style:  'tones' (the earcon alone) or 'droid' (the earcon, then a short
               chatter of the reply) -- what the switch turns on first.
               'r2', its older name, is read as 'droid' and saved so.
       Volume: 0..100, applied by the client that plays it.
       OnReply, OnAsk, OnFailed, OnBackground: which events sound -- a
               reply done, an approval or question waiting, a failed turn,
               a background job finished. *)
  TSoundsConfig = record
    Style:        string;
    Volume:       Integer;
    OnReply:      Boolean;
    OnAsk:        Boolean;
    OnFailed:     Boolean;
    OnBackground: Boolean;
  end;

  (* TSTTConfig - speech to text ("stt" in config.json); PasClaw.STT does
     the listening.
       Engine:   '' = automatic (whisper when its model is downloaded,
                 else replicate when there is a key, else off), 'whisper',
                 'replicate' or 'off'.
       Model:    the local Whisper model's name ('' = base.en).
       SherpaModel: the model the "sherpa" engine (Parakeet, Moonshine, on
                 this computer) listens with ('' = whichever is downloaded).
       Language: 'en', 'de', ... for a multilingual model ('' = English). *)
  TSTTConfig = record
    Engine:   string;
    Model:    string;
    Language: string;
    SherpaModel: string;
    { a Wyoming speech-to-text server (wyoming-faster-whisper and the like): host:port }
    Wyoming:     string;
    { the Gemini model the "gemini" engine transcribes with ('' = PasClaw's default) }
    GeminiModel: string;
  end;

  (* TAutoRouterConfig -- task-difficulty router (UltraCode-Shim
     shape). When Enabled and EasyProvider names a configured
     provider, the agent classifies each user message as
     easy / abstain / hard and routes the easy ones to
     EasyProvider for this turn; everything else stays on the
     primary. The existing Cfg.Fallbacks chain still applies on
     error -- the router only picks which provider gets called
     FIRST.
       Enabled:        master switch, default False.
       EasyProvider:   name of a configured provider (must appear
                       in Cfg.Providers[].Name). Operators picking
                       a fallback during onboarding land here.
       EasyModel:      optional model override on EasyProvider;
                       empty = use that provider's catalog default
                       (resolved by NewProviderFromConfig).
       EasyMaxTokens:  messages above this token estimate are
                       never routed easy. Default 500. Operators
                       working on prose-heavy projects can raise
                       this; coding-heavy work usually wants the
                       default. *)
  (* TRouterWeights -- weights for the structural complexity score the
     auto-router computes per turn (Wayfinder-shaped: score a prompt's
     structure + length, decide locally, no model call). The score is a
     logistic (0..1) of a weighted linear sum of cheap features; the router
     routes a turn to the cheap/easy tier when score <= Threshold (and the
     categorical safety rails -- hard keyword, length cap, write/run-tool
     ambiguity -- don't veto it first). All fields optional in config; absent
     -> DefaultAutoRouterWeights. Tuning by hand is the intended workflow:
     watch the score readout, nudge weights. Length dominates on purpose --
     Wayfinder's own data found the lexical signals lost to a length
     baseline, so we keep those weights modest. *)
  TRouterWeights = record
    Tokens:       Double;   { per estimated token (the dominant term) }
    CodeFence:    Double;   { per ``` fence -- code blocks signal real work }
    ListItem:     Double;   { per list line (-, *, "N.") }
    Heading:      Double;   { per markdown heading line }
    HardKeyword:  Double;   { per hard-keyword hit (raises score) }
    EasyKeyword:  Double;   { per easy-keyword hit (lowers score) }
    WriteRunTool: Double;   { write/run tool present in the loop }
    Bias:         Double;   { intercept }
    Threshold:    Double;   { route easy when score <= this (default 0.5) }
  end;

  TAutoRouterConfig = record
    Enabled:       Boolean;
    EasyProvider:  string;
    EasyModel:     string;
    EasyMaxTokens: Integer;
    Weights:       TRouterWeights;   { structural-score weights + threshold }
  end;

  (* TSkillDistillerConfig -- the post-turn "should this become a
     reusable skill?" pass (Hermes-style autonomous skill creation).
     After a qualifying turn the agent hands the tool trace to a small
     LLM call which either emits a draft SKILL.md or declines. The
     draft is staged (or auto-committed; see TSelfImprovingSkillsConfig)
     -- it does NOT take effect mid-session: like a hub install, the
     next agent start re-scans workspace/skills and picks it up.
       Enabled:       master switch, default False.
       MinToolCalls:  only consider turns that dispatched at least this
                      many tool calls (proxy for "non-trivial workflow
                      worth capturing"). Default 5, matching Hermes.
       Model:         optional model override for the distiller call;
                      empty = use the turn's own model. Point this at a
                      cheap model (Haiku) to keep the tax low. *)
  TSkillDistillerConfig = record
    Enabled:      Boolean;
    MinToolCalls: Integer;
    Model:        string;
  end;

  (* TSelfImprovingSkillsConfig -- agent-authored skills (Hermes
     "self-improving skills" port). Three independent, all-opt-in
     capabilities plus a shared safety guard:

       SelfManage           registers the `skill_manage` tool so the
                            model can create / edit / patch / remove
                            skills on disk during a turn. Default False.
       ProgressiveDisclosure registers `skills_list` / `skill_view` and
                            switches the system prompt's SKILLS section
                            from "inline every skill" to a short
                            "list/view on demand" blurb -- keeps the
                            prompt small once a deployment accrues many
                            skills. Default False (today's full-catalog
                            behaviour preserved).
       AutoApprove          when True, skill_manage / the distiller write
                            straight to workspace/skills/<name>/; when
                            False (default) writes stage under
                            workspace/skills/.pending/<id>/ awaiting
                            `pasclaw skills approve <id>` (or the gateway
                            / web UI approve action). The operator is the
                            quality judge -- there is no automated utility
                            evaluator.
       GuardDeny            extra case-insensitive substrings appended to
                            the built-in dangerous-pattern denylist that
                            rejects a model-authored `shell:` skill body
                            before it is staged (rm -rf, curl|sh, etc).
       Distiller            see TSkillDistillerConfig. *)
  TSelfImprovingSkillsConfig = record
    SelfManage:            Boolean;
    ProgressiveDisclosure: Boolean;
    AutoApprove:           Boolean;
    GuardDeny:             array of string;
    Distiller:             TSkillDistillerConfig;
  end;

  (* TPromptCacheConfig -- provider-side prompt caching.
       Enabled: gate; when False, no cache_control breakpoints are
                emitted and no prompt_cache_key is sent. Default True.
       TTL:     "" (default 5m) | "1h" (extended; Anthropic only).
                Other strings pass through verbatim on Anthropic; OpenAI
                ignores this field (auto-managed cache TTL).
     Cache keying for OpenAI's prompt_cache_key is automatic -- Cmd.Agent
     hands the persistent session id down through TChatOptions.CacheKey
     so each conversation gets its own cache bucket. *)
  TPromptCacheConfig = record
    Enabled: Boolean;
    TTL:     string;
    (* Keep-alive (PasClaw.Gateway.Warm): after four idle minutes the
       gateway sends one minimal request every four minutes, same system
       block and tools, until thirty minutes after the last real turn,
       so a short TTL does not throw the cached prefix away between
       turns. Each ping is a billed request; counted in /v1/stats. Off
       by default -- worth little with the default 1h TTL. *)
    Warm:    Boolean;
  end;

  (* TPromptSuggestionsConfig -- "prompt_suggestions": the grey guess at
     the user's next message a client shows in an empty composer when a
     turn ends (POST /v1/suggest, PasClaw.Agent.Suggest).
       Enabled:          the route answers "skipped":"disabled" when off.
                         Default True.
       Context:          "auto" (default) | "recent" | "session". What the
                         model is shown: "recent" is the last reply and the
                         user's recent prompts; "session" is the turn's own
                         request (system prompt, tools, history) so a
                         provider's prompt cache serves it; "auto" takes
                         "session" only when the session's last turn read
                         from the cache under five minutes ago, its history
                         is under MaxSessionTokens and the provider is not
                         the relay. Never "session" on the relay.
       History:          the user's prompts "recent" includes. Default 10.
       MaxSessionTokens: "auto"'s ceiling for "session" (chars/4).
                         Default 50000. *)
  TPromptSuggestionsConfig = record
    Enabled:          Boolean;
    Context:          string;
    History:          Integer;
    MaxSessionTokens: Integer;
  end;

  (* TStreamReliabilityConfig is declared in PasClaw.Stream.Reliability
     -- this unit re-exports nothing, just folds the record into
     TConfig as the persisted operator-facing shape. See the
     unit comment in PasClaw.Stream.Reliability for the four
     knobs and their semantics. Operators tune via config.json
     under "stream_reliability": {...} OR via the well-known
     env vars (UC_EMPTY_RETRY_ATTEMPTS, UC_EMPTY_RETRY_BACKOFF_MS,
     UC_STREAM_IDLE_TIMEOUT_SEC, UC_TOOL_CALL_REPAIR); env wins
     over config.json. *)

  (* Anthropic-only: register Anthropic's server-side web tools
     (web_search_20260209 / web_fetch_20260209) in the request's
     tools array. Claude runs the queries / fetches on Anthropic's
     side and stitches the results into the final response -- no
     round-trip through PasClaw's tool loop, no SearXNG / curl on
     the operator's box.

     Off by default. Only the Anthropic provider honours these;
     OpenAI / Gemini / others ignore them. When one of these is on,
     the Anthropic builder also drops any user-registered tool whose
     name collides (e.g. the local web_search tool) to avoid a
     duplicate-name 400 from the Messages API.

     MaxUses bounds how many times Claude may call the tool per turn;
     0 means "let Anthropic apply its default". See:
     https://platform.claude.com/docs/en/agents-and-tools/tool-use/overview *)
  TAnthropicServerToolsConfig = record
    WebSearch:        Boolean;
    WebSearchMaxUses: Integer;
    WebFetch:         Boolean;
    WebFetchMaxUses:  Integer;
  end;

  (* OpenAI Chat Completions: opt-in server-side web search.
     Emits "web_search_options": {} as a top-level request field
     when WebSearch is True. Only OpenAI's search-capable models
     honour the field -- currently `gpt-5-search-api` (and the
     deprecated `gpt-4o-search-preview` / `gpt-4o-mini-search-preview`,
     shutdown 2026-07-23). The operator must set Cfg.DefaultModel
     (or per-call model) to one of those; on `gpt-4o` and friends
     OpenAI silently ignores the field.

     Off by default. Third-party OpenAI-compatible endpoints
     (Groq, OpenRouter, Together, vLLM, Ollama) do NOT recognise
     web_search_options -- flipping this on while pointed at one
     of them is harmless but pointless.

     Unlike Anthropic's tools-array entry, this is a top-level
     parameter -- it does NOT collide with a user-defined
     `web_search` function tool. Both can be active at once.

     See: https://developers.openai.com/api/docs/guides/tools-web-search *)
  TOpenAIServerToolsConfig = record
    WebSearch: Boolean;
  end;

  (* Gemini: opt-in server-side Google search grounding.
     Emits a `google_search` entry inside the top-level `tools`
     array with an empty config object as its value, when
     GoogleSearch is True. Gemini executes the search server-side
     and returns grounded text; no local web_search tool runs.

     Model gating happens at the Gemini provider's BuildRequest
     boundary (IsGemini3OrLater), so default-on is safe across
     the model matrix:
       Gemini 3.x+        always emitted; combines with
                          functionDeclarations on the same request.
       Gemini 2.x         emitted only when no local tools are
                          registered. Mixing google_search with
                          functionDeclarations 400s on 2.x; the
                          provider silently suppresses the search
                          this turn to preserve the user's tools.
                          With no local tools, the bare
                          google_search request works.
       Gemini 1.5 / 1.0   `google_search` is the wrong wire shape
                          (1.x used `google_search_retrieval`,
                          which we don't emit). Bare google_search
                          requests 400. Operators on 1.x should
                          set google_search: false in config.json
                          or move to a 2.x+ model. The catalog
                          default is gemini-3.5-flash so the
                          common path "just works".

     On-by-default. Most operators picking Gemini want grounding;
     leaving it off would hide a free capability. Operators who
     embed a custom function tool named "google_search" (rare --
     the name collides with the Anthropic/OpenAI patterns) will
     hit a duplicate-name 400 on Gemini and should disable this. *)
  TGeminiServerToolsConfig = record
    GoogleSearch: Boolean;
  end;

  (* "advisor": a second model the agent can consult mid-task through the
     `advisor` tool (PasClaw.Agent.Advisor). Off while Model is empty --
     there is no sensible default model to send a transcript to.
     MaxCallsPerTurn bounds how often one user turn may ask (each call is a
     request carrying the transcript); MaxContextChars bounds the transcript
     sent, keeping the most recent part. *)
  TAdvisorConfig = record
    Provider:        string;    { a providers[] name; '' = default_provider }
    Model:           string;    { '' = no advisor }
    MaxCallsPerTurn: Integer;
    MaxContextChars: Integer;
  end;

const
  AdvisorDefaultMaxCallsPerTurn = 3;
  AdvisorDefaultMaxContextChars = 60000;

type

  TConfig = class
  public
    DefaultProvider: string;
    DefaultModel:    string;
    { Provider names (matching TProviderConfig.Name) to try after
      DefaultProvider when the primary returns a retryable error
      (HTTP 429 / 5xx, network/TLS failure). Walked in order. Empty
      array (default) means no fallback -- primary failure surfaces
      directly. Configured via `pasclaw auth fallback openai gemini`
      or by editing config.json's "fallbacks": ["openai","gemini"]. }
    Fallbacks:  array of string;
    { Optional per-fallback model override, parallel to Fallbacks by index.
      When FallbackModels[i] is non-empty the loop retries Fallbacks[i] with
      THAT model instead of the provider's catalog default. This is what makes
      a same-provider fallback useful: "fallbacks":["anthropic"] +
      "fallback_models":["claude-sonnet-4-6"] retries Sonnet on one key when
      Opus is rate-limited / overloaded (per-model limits are real on both the
      subscription and the API). Empty entry / shorter array -> that fallback
      uses its catalog default, exactly as before. Configured by editing
      config.json's "fallback_models". }
    FallbackModels: array of string;
    Gateway:    TGatewayConfig;
    Diagnostics: TDiagnosticsConfig;  { OpenTelemetry traces -- see TOtelDiagnosticsConfig }
    Sandbox:    TSandboxPolicy;
    Providers:  array of TProviderConfig;
    MCPServers: array of TMCPServer;
    (* MCPProgressiveDisclosure -- Hermes-style lazy reveal for MCP tools
       (parallel to SelfImprovingSkills.ProgressiveDisclosure on the
       skills side). When True, MCP tools register into the dispatcher
       as usual but with IsDeferred=True so TToolRegistry.ToProviderDefs
       strips them from the provider's `tools` array. The system prompt
       gains a "## Deferred Tools" pointer listing names only, and a
       `tool_search` tool (PasClaw.MCP.Disclosure, modelled on Claude
       Code's ToolSearch) loads the schema for matched names + Reveal()s
       them so the next ToProviderDefs call surfaces them as callable.

       Default True. Fat catalogs (Replicate MCP ships ~50 tools, the
       GitHub MCP ships ~50+, several stacked easily reach 100+) make
       lazy reveal the right floor -- the prompt cost of every MCP
       schema every turn dominates the bill on turns that touch zero
       MCP tools, and tool_search reveals on demand at a one-turn cost
       per first-use. Operators with one or two tiny servers can flip
       off via onboarding (default N to the prompt) or hand-edit if
       the +1 turn isn't worth the savings.

       Safe even with zero MCP servers configured -- tool_search is
       still registered but DeferredNames is empty, so every call
       returns "No deferred tools" and the system-prompt section
       emits empty. *)
    MCPProgressiveDisclosure: Boolean;
    (* BuiltinProgressiveDisclosure -- the same lazy reveal, pointed at the
       BUILT-IN long tail (the db_, workflow_, spawn and session_ prefixes) rather than
       MCP tools. Measured on a gateway turn that wrote and compiled a
       250-line program: tool schemas were 74% of a 33 KB request and the
       conversation was 4%; deferring these 18 tools removes 13 KB from
       every request. Costs one extra turn the first time such a tool is
       used. Default True for the same reason MCP disclosure is -- the
       gateway/serve profile registers 34 tools and most turns touch a
       handful. Off leaves every schema in every request. *)
    BuiltinProgressiveDisclosure: Boolean;
    (* MCPCompactResults -- re-encode rectangular MCP tool results as a
       table before they enter the conversation.

       A result is re-sent on every later turn, so an array of objects pays
       for its repeated column names once per turn for the rest of the
       session. Measured on a representative row result: 55% fewer
       characters, and only the text the model reads changes -- the raw
       result JSON is untouched, so structured consumers are unaffected.

       Conservative by construction: only genuinely rectangular, all-scalar
       results convert, delimiters inside values are escaped, and a
       conversion that would not come out shorter is declined. See
       PasClaw.MCP.Compact. *)
    MCPCompactResults: Boolean;
    (* MCPOAuthClientMetadataURL -- `mcp_oauth_client_metadata_url`: the
       HTTPS URL of a Client ID Metadata Document (CIMD) the operator hosts
       for PasClaw. When an MCP server's authorization server advertises
       client_id_metadata_document_supported, `pasclaw mcp auth` uses this
       URL as its client_id instead of registering a client (Dynamic Client
       Registration, deprecated in MCP 2026-07-28). Empty (the default):
       PasClaw hosts no such document, so DCR is used as before. *)
    MCPOAuthClientMetadataURL: string;
    (* Compaction -- conversation-history compaction knobs, threaded
       into every RunToolLoop site (CLI agent, gateway chat, desktop
       page generation). The "compaction" block was DOCUMENTED long
       before anything read it: sessions.md described these keys while
       all four call sites hardcoded DefaultCompactOptions, so setting
       them silently did nothing. The mechanics -- what the threshold
       triggers, what the retention budget keeps, where the summary
       lives -- are PasClaw.Agent.Compact's header. *)
    Compaction: TCompactionConfig;
    Prune:      TPruneConfig;
    (* PlanModel -- the model for work that is thinking rather than
       doing: `pasclaw plan`, and the pruner's judgement call about what
       a session still needs. The counterpart to FastModel at the other
       end of the range, and empty means the same thing there as here --
       use the main model, do not go looking for another one. *)
    PlanModel:  string;
    Crons:      array of TCronEntry;
    Skills:     array of TSkillEntry;
    Subagents:  TSubagentSpecArray;  { see comment on the type alias }
    (* Master switch for the spawn / spawn_background tools. Default True, so a
       built-in "general-purpose" subagent (inheriting the parent's tools) is
       available out of the box even with no `subagents` configured -- spawn
       works without setup. Set false to remove the spawn tools entirely (e.g.
       to forbid fan-out / cap token spend). Configured `subagents` are still
       honoured when on; they appear alongside general-purpose. *)
    SubagentsEnabled: Boolean;
    WebSearch:  TWebSearchConfig;
    ComputerUse: TComputerUseConfig;
    TTS:        TTTSConfig;
    STT:        TSTTConfig;
    Sounds:     TSoundsConfig;
    PromptCache: TPromptCacheConfig;
    PromptSuggestions: TPromptSuggestionsConfig;
    (* Sender allowlist -- canonical PasClaw.Identity strings or
       wildcards ("slack:U123", "telegram:*", "*"). Channels call
       PasClaw.Identity.IsAllowedSender(Identity, AllowSenders)
       before invoking the agent; empty array = no gate (matches
       picoclaw's pkg/channels/base.go IsAllowedSender semantics).
       Configure via "allow_senders": [...] in config.json. *)
    AllowSenders: array of string;
    (* On-by-default since PR #289: when True, Cmd.Agent.NewBuiltinRegistry
       registers vault_search and vault_get for the model -- read-only
       HTTP GETs against the curated pasclaw.dev registry, no execution
       path. The onboarding flow asks (default Y). Operators who don't
       want any HTTP from this surface can flip it off in config.json. *)
    VaultToolsEnabled: Boolean;
    (* On-by-default since PR #289: register the web_fetch tool in
       Cmd.Agent / Cmd.Gateway / Cmd.Serve. Picoclaw historically
       leaves it off (its model uses shell + curl), but PasClaw runs
       fine in sandboxed containers where curl isn't available, so
       the default is now on. Onboarding asks (default Y); operators
       who don't want outbound HTTP from the agent flip it off. *)
    WebFetchEnabled:   Boolean;
    (* The profile name LoadConfig actually resolved and applied, or ''
       when no layer named one. Runtime-derived, never read from or
       written to config.json -- FromJSON does not touch it. Exists so
       callers that need to know what THIS process is running under
       (the session store stamping a new session, the gateway, a UI
       showing the active profile) read one answer instead of
       re-walking the precedence chain and drifting from it. *)
    ProfileName:       string;
    (* Bounded same-provider retry on an explicitly transient HTTP status
       (408 / 429 / 5xx) before the fallback walk. 0 disables.

       Applied to status <= 0 only when the error says the connection
       stalled or broke mid-call -- a read timeout ("Operation too slow"),
       a reset, a stream that ended early (ToolLoop's
       IsTransientTransportFailure): the same request usually goes through.
       NOT to the other status <= 0 answers. IsRetryableStatus counts all of
       them as retryable, but they include every permanent local
       misconfiguration -- a relay with no gateway, a missing OpenSSL
       handler, an unresolvable host. Retrying those just buys latency
       before the identical failure, and the fallback walk already covers
       "this provider is down". *)
    ProviderRetryAttempts:  Integer;
    ProviderRetryBackoffMs: Integer;
    (* The longest wait a provider may ask for before a retry (a 429's
       Retry-After, Gemini's RetryInfo) that the retry still honours. A
       per-minute limit asks for seconds and is worth the wait; a daily
       quota asks for hours, and then there is no retry -- the fallback
       walk or the error comes at once. Default 60000. *)
    ProviderRetryMaxWaitMs: Integer;
    (* "provider_timeout_seconds": the longest a model request waits for
       the next bytes of its answer (PasClaw.Providers.Types.
       ProviderTimeoutSeconds). Default 600; at least 30. A streamed
       request gets bytes as the model writes; one that is not streamed
       gets nothing until the whole answer is written. *)
    ProviderTimeoutSec: Integer;
    (* "thinking": how hard the model of a main agent loop (a chat turn,
       `pasclaw agent`, the TUI, ACP, a subagent) is asked to think:
       "default" sends nothing, so the provider decides as it did before
       the key; "off" turns thinking off where the provider and model
       allow it; "low", "medium" and "high" ask for it, and each provider
       maps the level to its own parameters. Held as TChatOptions carries
       it: '' for "default". Background work -- compaction, pruning, the
       advisor, distilling, the auto-router -- never gets it. *)
    Thinking: string;
    (* ON by default: a turn that reaches its step limit while the model
       still wants tools gets one more model call, tools off, to say what
       it finished, what is left and the next step -- instead of ending on
       a tool result with nothing said. False restores the bare stop.
       config.json: max_iterations_wrapup. Applied process-wide through
       SetLimitWrapUpEnabled, like condense_reversible. *)
    MaxIterationsWrapUp: Boolean;
    (* ON by default: a read_file of lines the turn already showed the model
       (an earlier read, its own write_file, an edit_file's "now reads"
       snippet) of a file whose bytes have not changed since gets a short
       note pointing at that result instead of the text again
       (PasClaw.Tools.ReadTrack). config.json: repeat_read_skip. Applied
       process-wide through SetRepeatReadSkipEnabled. *)
    RepeatReadSkip: Boolean;
    (* After this many read-only calls in a row in a turn that can write,
       one note on the tool result, once per turn, asks the model to start
       writing if it knows enough. Default 10; 0 is off. config.json:
       read_streak_nudge. Applied process-wide through
       SetReadStreakNudgeDefault. *)
    ReadStreakNudge: Integer;
    (* The step limit of one turn: how many model calls it may make.
       0 (the default) keeps each surface's own number -- the gateway 25,
       `pasclaw agent` 8, `pasclaw acp` 50, the TUI 6. 1..MaxIterationsCeiling
       replaces those; a --max-iter / --max-iterations flag still wins
       (ResolveMaxIterations). Channels keep their own small limit and a
       subagent keeps its spec's. config.json: max_iterations. A value
       outside the range loads as the nearest end of it; PUT /v1/config
       refuses one instead. *)
    MaxIterations: Integer;
    (* OFF by default: when True, the model gets a `cron` tool that can
       list/add/remove scheduled jobs by editing config.json's crons[].
       Bounded by design -- a cron entry only runs an EXISTING operator-
       installed skill on a schedule, so the model can schedule but not
       author the work. Off by default because letting the model schedule
       background execution is an autonomy step operators should opt into;
       flip cron_tool_enabled=true in config.json. The running scheduler
       picks up the model's edits within one tick (config mtime watch). *)
    CronToolEnabled:   Boolean;
    (* The model to use for work that does not need the good one.

       Answer pages are the case that prompted it: a one-shot search page
       is summarise-and-format, and running it on the flagship costs more
       and takes longer for a page no better. Empty means "work it out" --
       the auto-router's easy tier if one is configured, else a known small
       model for the provider in use, else the main model unchanged.

       Deep research does NOT use it. That one plans, reads several sources
       and synthesises, which is the reasoning the main model is for. *)
    FastModel:         string;
    (* The desktop board's `project` / `task` tools.

       Off by default, and deliberately so: PasClaw's behaviour should not
       change for someone who never opens a desktop. The desktop clients
       drive the same store over HTTP without needing this -- turn it on
       only when you want the MODEL to manage the board itself.

       This gates `project` and `task`, the BOARD tools. It does not gate
       `desktop`, which arranges windows in a browser: that one is
       registered by `gateway` and `serve` regardless, because it does
       nothing without a desktop connected and the shell's routing is
       built on it. Gating it here meant a fresh install answered "tile
       the open windows" with a model that had no way to do it. *)
    DesktopToolsEnabled: Boolean;
    (* The `agent` tool: standing agents and the messages between them
       (PasClaw.Agents). Off by default for the same two reasons the
       board tools are -- it writes under the workspace, and a tool the
       model never needs is prompt budget every turn.

       Separate from desktop_tools_enabled rather than folded into it:
       that flag answers "may the model manage the project board", this
       one answers "may the model create colleagues and message them",
       and an operator can reasonably want either without the other. *)
    AgentToolsEnabled: Boolean;
    (* teams.claim_lease_minutes: how long an agent's claim on an active
       task lasts without the agent touching the task. The team tick hands
       back a task whose lease ran out while its holder runs no turn -- a
       claim held by a run that died (docs/team-board-plan.md, Phase 2).
       Default 120. *)
    TeamsClaimLeaseMinutes: Integer;
    (* decisions.channel: the configured channel (by name, from
       "channels") a new decision for the operator is posted to, so a
       question reaches a phone and not only an open desktop. '' = none.
       decisions.answer_from: the sender identities ("telegram:12345")
       whose "D12 yes" reply in a chat with one of the bots answers a
       decision. Empty = no channel may answer -- allow_senders alone is
       not enough, because an empty allow_senders lets anyone talk to the
       bot, and a decision is the operator's call. *)
    DecisionsChannel:    string;
    DecisionsAnswerFrom: array of string;
    (* Per-Chat() wait timeout in milliseconds for the relay provider
       (PasClaw.Providers.Relay -- the pull-worker pattern). 0 = use
       the Pascal default RelayDefaultWaitTimeoutMs (5 minutes).
       Operators with a flaky worker that takes ages to connect set
       this to 30 minutes or longer; operators wanting fast fallback
       to the next provider in the chain set it lower. Sentinel: a
       configured 0 keeps PasClaw on the built-in default so a future
       bump to the constant flows through without operator action. *)
    RelayWaitTimeoutMs: Integer;
    (* The model's context window in tokens, as the operator states it.
       Compaction's threshold follows it (the window less a reserve,
       PasClaw.Agent.Compact.ThresholdForWindow) unless
       compaction.threshold_tokens is set, and the gateway's context
       breakdown (/v1/context, the web UI's Context panel) draws against
       it. 0 (the default): not stated -- the provider's model list is
       asked (PasClaw.Providers.Models.KnownContextWindow), and with no
       answer compaction uses 80K and the breakdown draws against that. *)
    ContextWindow: Integer;
    (* On-by-default: when True, memory_search uses a hybrid keyword
       (FTS5 BM25) + vector (sqlite-vec ANN) index over
       workspace/memory/ files, fused via Reciprocal Rank Fusion.
       Mirrors picoclaw/nanobot's hybrid memory store.

       The vector half runs locally -- an ONNX-Runtime'd embedding
       model (e.g. all-MiniLM-L6-v2 / bge-small) embeds query text
       and indexed chunks at write time. No outbound API calls;
       embeddings never leave the host.

       Provisioning is deferred until first use. Onboarding records
       the operator's preference here; the runtime path (download
       ONNX Runtime DLL, embedding model weights, sqlite-vec
       extension) lives in PasClaw.Memory.Vector (follow-up PR).
       When False, memory_search degrades to FTS5-only (the
       current behaviour on main) -- operators who don't want
       300+MB of model weights on disk can flip this in
       config.json or answer 'n' at onboarding. *)
    VectorSearchEnabled: Boolean;
    (* Second-stage reranking of memory_search / kb_search candidates by a
       local ONNX cross-encoder (PasClaw.Memory.Rerank). Off by default: it
       needs the reranker model provisioned (`pasclaw memory provision
       --rerank`) and adds a per-query scoring pass over the candidate pool.
       When on, retrieval widens the first-stage (RRF) pool, rescores each
       (query, candidate) pair with the cross-encoder, and truncates back to
       K -- more precise ordering than the bi-encoder cosine alone. Falls
       back silently to the RRF order when the reranker isn't loadable, so
       flipping this on without provisioning is a no-op, never an error. *)
    RerankSearchEnabled: Boolean;
    (* Reranker model id (registry key in PasClaw.Memory.Rerank, e.g.
       'ms-marco-minilm' or 'bge-reranker-base'). Empty = the built-in
       default (ms-marco-minilm). Selects which cross-encoder the /v1/rerank
       endpoint and the RerankSearchEnabled retrieval stage load. Set by
       `pasclaw memory provision --rerank[-model KEY]`. *)
    RerankModel:         string;
    (* Which reranker backend to use: 'auto' (default) prefers the local ONNX
       cross-encoder and falls back to asking the configured chat model when
       no local model is provisioned; 'local' uses only the ONNX model (503 /
       no-op when absent); 'llm' always asks the chat model; 'off' disables
       reranking. The LLM backend (PasClaw.Memory.Rerank.LLM) needs no model
       download -- a frontier model reranks well but costs one provider call
       per rerank, so it is the fallback, not the retrieval default. *)
    RerankBackend:       string;
    (* Render markdown the model emits as ANSI-styled text in the
       terminal (PasClaw.Markdown.Render). On by default -- terminal
       surfaces (pasclaw agent, pasclaw tui) call into it; serve /
       gateway leave it off because they return JSON to clients
       where ANSI escapes would be wrong. Flip in config.json or
       via --no-render-markdown on the agent command. picoclaw
       doesn't render markdown at all and emits raw stars / hashes;
       nanobot gets it for free via Python's rich library. *)
    RenderMarkdown:    Boolean;
    (* Cap on per-tool-result bytes that enter the LLM context window.
       When > 0, RunToolLoop diverts overlong tool outputs into the
       process-lifetime PasClaw.Tools.OutputCache and replaces the
       in-context body with a head + tail snippet plus a handle the
       model can dereference via `tool_output_get`. Default
       DefaultToolOutputCap (24576 ≈ 6K tokens); 0 turns the cap off
       (legacy verbatim behaviour) via "tool_output_cap": 0 in
       config.json. *)
    ToolOutputCap:     Integer;
    (* Persist per-session usage counters (tokens, turns, tool calls,
       truncation savings) into the session JSON so /v1/stats can
       aggregate across sessions for the gateway / web UI. Default
       False (opt-in via onboarding) -- when off, the tool-loop
       hooks short-circuit and the schema diff vs. pre-feature
       sessions is zero. The TUI's /stats overlay is independent of
       this flag (it keeps an in-memory accumulator), so flipping
       it off doesn't disable the in-process view. *)
    StatsCollectionEnabled: Boolean;
    (* Per-edit checkpoints + `/undo`. When True, fs_write and
       fs_edit_hashline snapshot the pre-edit bytes of every file they
       touch into workspace/checkpoints/<session-id>/turn-NNNN/ before
       writing; the TUI's /undo command rewinds N turns by restoring
       those captures. Off by default because it can be heavy -- a
       turn that overwrites a 5 MB generated file copies the whole 5 MB
       per turn. KeepLast caps how many turn dirs survive (older auto-
       pruned). 0 means default (32). Opt in via `pasclaw onboard` or
       by flipping checkpoints_enabled in config.json. *)
    CheckpointsEnabled:    Boolean;
    CheckpointsKeepLast:   Integer;
    (* Opt-in (default OFF): after each turn, run one LLM pass that
       distils durable facts from the latest exchange and stores them in
       workspace/memory/facts.db (PasClaw.Memory.Distill + .Facts). Uses
       the chat provider -- NOT the embedding model -- so it needs no
       `memory provision` / ONNX download; just a configured provider.
       Independent of vector_search_enabled. Costs ~one extra LLM call
       per turn, which is why it's off unless the operator asks. *)
    MemoryDistillEnabled:  Boolean;
    { Serve the /v1/workflows endpoints (list/create/run) in the gateway. On by
      default. The workflow_save/list/run agent tools register alongside skills
      regardless; this flag gates the HTTP surface for locked-down deploys. }
    WorkflowsEnabled:      Boolean;
    (* A workflow the AGENT saves (workflow_save) goes straight into use
       instead of waiting in workflows/.pending for the operator's approval.
       Off by default: a saved workflow becomes a tool (wf_<name>) that
       other agents can call over MCP, so what the agent writes there is
       reviewed first, like an agent-authored skill. *)
    WorkflowsAutoApprove:  Boolean;
    (* Raw JSON of the "database" array (a list of named SQL connections for the
       db_* tools). DatabaseJSON is env-EXPANDED (markers resolved) -- it carries
       live credentials and is what SetDBConfigFromJSON hands the connector; it
       is NEVER written back to disk. DatabaseRawJSON is the PRE-expansion
       section (placeholders intact) and is the one ToJSON re-emits, so an env
       secret marker survives a save/load round-trip instead of leaking the
       resolved secret into config.json. Both empty when no "database" key is
       present. *)
    DatabaseJSON:          string;
    DatabaseRawJSON:       string;
    (* The "guide" section as config.json itself has it (Codex review on
       #828). A profile's guide applies first and the file's on top, so a
       save that wrote only what differs from the defaults dropped the
       file's explicit overrides -- self_review.enabled:false under the
       guided profile came back on at the next load -- and a save under a
       profile baked the profile's values into the file. ToJSON re-emits
       this section as it was; GuideConfigToJSON is for a config with no
       file section and no profile. *)
    GuideRawJSON:          string;
    (* Byte budget for the always-on "durable facts" block injected into
       the system prompt when MemoryDistillEnabled. Facts are tiny, so the
       whole active set usually fits; past the budget the newest/highest-
       confidence win and the rest stay reachable via memory_search. This
       is a WHOLESALE block, deliberately NOT relevance-sliced like
       OrientTaskAware -- standing memory shouldn't narrow to the current
       query. 0 disables auto-injection (facts become search-only).
       Default 2000 (~30 facts). *)
    MemoryFactsBudget:     Integer;
    (* Byte budget for EACH always-injected memory file -- SOUL.md,
       USER.md, MEMORY.md, today's and yesterday's note. These are the
       tier the model reads every single turn without searching, so they
       should hold only what still matters in six months; a file that
       outgrows the budget is cut at a line boundary with a note saying
       how much was left out and that memory_search reaches it. 16 KB is
       roughly 200 lines of prose -- generous for a curated file, tight
       enough that a daily note used as a scratchpad cannot quietly eat
       the prompt. 0 = no cap (the pre-budget whole-file behaviour). *)
    MemoryCoreBudgetBytes: Integer;
    (* The model for work that happens in the background and is not the
       user's turn: fact distillation, history compaction, the heartbeat,
       the goals judge, and the maintenance pass's review. Most of that is
       summarise-and-extract, which a small model does as well as the
       flagship at a fraction of the cost -- the setups that run cheaply
       for months put 70-80% of calls on a small or local model this way.
       Empty = fall back to fast_model, then to the main model; set it to
       a model name on the default provider. *)
    BackgroundModel:       string;
    Maintenance:           TMaintenanceConfig;
    (* "sessions": { "cleanup_days": N } -- remove chats untouched for N
       days, with their subagents, in the maintenance pass. 0 (the
       default) never removes a chat. Never a pinned chat, a project's, or
       one with work under way; see PasClaw.Session.Subagents
       CleanupIdleChats. *)
    SessionsCleanupDays:   Integer;
    Backup:                TBackupConfig;
    Verification:          TVerificationConfig;
    (* Guided runs (PasClaw.Agent.Guide): rules on tool calls and results,
       a finish gate and a fresh-context self-review. Off by default; the
       `guided` built-in profile turns it on. See docs/guided-runs.md. *)
    Guide:                 TGuideConfig;
    DecisionModels:        TDecisionModelsConfig;
    (* Wall-clock bound, in seconds, on every shell_exec / execute_code /
       shell-skill command. Before this there was none: a command that
       never returned hung the turn for good. On expiry the child is
       killed and the tool reports exit=124 with a "timed out" note, which
       the model can act on. shell_exec's `timeout_sec` argument overrides
       it per call. 0 = no bound. *)
    ShellTimeoutSec:       Integer;
    (* execute_code.default_lang: the language a script with no `lang`
       runs as -- auto (Python when a working Python is found, else
       PowerShell on Windows, bash elsewhere and under a non-local shell
       backend), python, bash, powershell, node, php or pascal.
       Canonical (PasClaw.Tools.CodeLang.NormalizeCodeLang); a word it does
       not know loads as auto. Applied by ApplyConfigGlobals, and live by
       PUT /v1/config. *)
    ExecuteCodeDefaultLang: string;
    (* The default for mcp_servers[].codemode. On: an MCP server's tools
       live behind execute_code scripts (see TMCPServer.CodeMode) -- the
       OpenCode 2.0 shape, and the one that keeps fat catalogs (GitHub,
       Replicate) out of the prompt entirely rather than one tool_search
       away. Off: every server is classic unless it says codemode: true. *)
    MCPCodeModeDefault:    Boolean;
    (* How many background jobs -- spawn_background subagents and
       shell_background commands together -- may run at once per
       coordinator. Beyond it the tool refuses until one finishes. *)
    BackgroundJobsMax:     Integer;
    (* Ordered permission rules, evaluated at tool dispatch after the
       mode gates: [{tool, resource?, effect: allow|deny|ask}], last
       match wins, no match = no opinion (the older gates still apply).
       See PasClaw.Permissions. A second list of the same shape lives in
       <home>/policies.json, outside this file, so the gateway's config
       endpoint cannot loosen it; ApplyConfigGlobals installs both. *)
    Permissions:           TPermRuleArray;
    (* How long an "ask" waits for a human before it counts as deny, in
       seconds. The TUI and CLI askers wait for a key; the gateway asker
       waits for POST /v1/permissions/<id>. *)
    PermissionsAskTimeoutSec: Integer;
    (* When a person is asked before a tool call: important (default --
       what the rules above and the built-in consent checks ask about),
       always (every call to a tool that is not read-only), never
       (nothing is asked; a deny and a policies.json ask still hold).
       "permissions_ask_before"; see PasClaw.Permissions. *)
    PermissionsAskBefore:  TAskBeforeLevel;
    (* The level was given in what FromJSON last read, whatever its value.
       ToJSON then writes it even when it is the default: with a profile
       that says "never", an operator's own "important" has to be on disk
       to win at the next load. LoadConfig clears it after the profile
       layers, so only config.json's own word counts. *)
    PermissionsAskBeforeSet: Boolean;
    Worktree:              TWorktreeConfig;
    Cli:                   TCliConfig;
    (* Instruction sources appended to the Project Rules section after
       AGENTS.md: files and globs relative to the workspace
       ("docs/style.md", "rules/*.md") and http(s) URLs (fetched through
       the SSRF guard, cached 24 h). See BuildInstructionsSection. *)
    Instructions:          array of string;
    (* On-by-default: scan tool output / recalled memory / stored
       skill descriptions for prompt-injection patterns and annotate
       hits with a warning banner (PasClaw.Promptware). A lowercase
       substring scan over bytes already in memory -- effectively
       free. "promptware_enabled": false opts out. *)
    PromptwareEnabled:     Boolean;
    (* Off-by-default: when True AND the caller passes a task hint to
       BuildSystemPrompt, the MEMORY section injects only the
       sections of MEMORY.md / daily notes that lexically overlap the
       task, instead of the whole files (PasClaw.Agent.Orient). Whole-
       file injection stays the default because slicing changes what
       the model sees -- operators opt in per-run with
       `pasclaw agent --orient` (--no-orient forces it back off), or
       persistently via "orient_task_aware": true, once their MEMORY.md
       outgrows the always-inject budget. *)
    OrientTaskAware:       Boolean;
    (* Off-by-default since PR #289: reversible condensation (CCR,
       headroom-inspired). When True, a condenser (JSON, shell
       filters) that actually shrinks tool output stashes the
       ORIGINAL under a fresh OutputCache handle and appends a footer
       naming it -- the model gets the structural view by default and
       can call tool_output_get when the shape isn't enough.
       tool_output_get registers whenever this is on OR
       Cfg.ToolOutputCap > 0. Flipped to off-by-default because
       silently rewriting `ls -l`/`grep` output into a structural
       view surprised operators on fresh deploys (PR #289). Onboarding
       asks (default N). *)
    CondenseReversible:    Boolean;
    (* HashlineEnabled gates fs_edit_hashline ONLY (PR #314: split the
       previous bundled gate -- fs_grep now registers unconditionally
       because its ripgrep-inspired optimisations beat shell_exec grep
       on real codebases and on Windows it's the only grep available).
       The flag also controls fs_read's default output format
       (hashline-prefixed vs raw bytes).

       Default True everywhere. The bench (bench/swe/README.md) found
       that smaller models (Haiku-class) mis-author the hashline
       anchor/payload format and burn turns recovering; operators on
       small-model deployments opt out via onboarding's PromptHashline
       (default N skips it) or the --no-hashline CLI flag. Both gate
       layers compose: CLI flag OR config off = drop the
       fs_edit_hashline registration. *)
    HashlineEnabled:       Boolean;
    (* Proactive periodic wake-up (picoclaw / openclaw heartbeat).
       Off by default. When Enabled, the standalone `pasclaw
       heartbeat` daemon (and the gateway / serve embedders, when
       they're set up to host it) reads workspace/heartbeat.md every
       IntervalMins minutes, runs RunToolLoop on its body, and
       optionally posts the result to a named channel. Empty file or
       missing file = skip the tick (no spurious model call). *)
    Heartbeat:             THeartbeatConfig;
    (* Shell backend (PasClaw.Shell.Backend). sbLocal = today's
       behaviour (commands in the host process); sbDocker spawns a
       per-session container and `docker exec`s into it for
       shell_exec / execute_code. Onboarding picks the default;
       commands can override per-run with --backend. Phase 2 adds
       sbSSH; this enum is a forward declaration from
       PasClaw.Shell.Backend so the same identifier flows
       everywhere. *)
    ShellBackend:          TShellBackendKind;
    ShellBackendDocker:    TShellBackendDockerConfig;
    (* Named outbound channels for the send_message model tool.
       Empty (default) = tool not registered. Configured via
       config.json: "channels": [{"name":"team-alerts",
       "kind":"slack","target":"https://hooks.slack.com/..."}]. *)
    Channels:   array of TChannelEntry;
    AutoRouter:           TAutoRouterConfig;
    AnthropicServerTools: TAnthropicServerToolsConfig;
    OpenAIServerTools:    TOpenAIServerToolsConfig;
    GeminiServerTools:    TGeminiServerToolsConfig;
    Advisor:              TAdvisorConfig;
    StreamReliability:    TStreamReliabilityConfig;
    (* Agent-authored / self-improving skills. All sub-switches
       default off -- see TSelfImprovingSkillsConfig. *)
    SelfImprovingSkills:  TSelfImprovingSkillsConfig;
    (* Persisted profile selection (PR #291). Written by
       `pasclaw profile use <name>`, read by LoadConfig as the third-
       level fallback selector (after --profile and PASCLAW_PROFILE).
       Round-trips through FromJSON / ToJSON so SaveConfig from any
       config-mutating command (auth login, model set, /v1/config PUT,
       ...) preserves the operator's choice instead of dropping it on
       the next read -- Codex P2 on the original PR. Empty = no
       persisted profile. *)
    Profile:              string;
    (* Setup done: when, and by which client ('cli', 'web', 'desktop',
       'studio', 'fmx-desktop'). Written as "onboarding": {"done_at",
       "by"} when `pasclaw onboard` or a client's setup finishes, so
       every client knows it was done and none offers it again on its
       own (GET /v1/onboarding). Empty = never done. *)
    OnboardedAt:          string;
    OnboardedBy:          string;
    constructor Create;
    function  ToJSON: string;
    procedure FromJSON(const S: string);
  end;

function GetHome: string;
function GetConfigPath: string;
function LoadConfig: TConfig; overload;
(* config.json as written: no profile layer, ${VAR} markers kept, defaults
   for what the file leaves out (and for a missing or unreadable file).
   What a command that changes config.json loads and saves: LoadConfig's
   copy writes the profile's values into the file as the operator's own,
   and every ${VAR} secret as its value. *)
function LoadConfigAsWritten: TConfig;
(* Record that setup finished, by Client, now (UTC). *)
procedure MarkOnboarded(C: TConfig; const Client: string);

(* The model for background work -- distillation, compaction, heartbeat,
   the goals judge, the maintenance review. background_model if set, else
   fast_model if set, else '' meaning "whatever the caller would have used"
   (the main model). Both are names on the default provider; this never
   switches provider. Callers do
     M := BackgroundModelFor(Cfg); if M = '' then M := TheirModel;
   so a config with neither key behaves exactly as before. *)
{ verification.scenarios as an absolute directory ('' when off); a
  relative setting lives under <home>. }
function ResolveScenariosDir(Cfg: TConfig): string;

function BackgroundModelFor(Cfg: TConfig): string;
(* BackgroundModelFor, but only when the work runs on the default provider.
   background_model / fast_model are names on THAT provider; handing one to
   a --provider override, or to a provider a request picked, would send
   provider A a model name from provider B and the call would fail.
   ActiveProviderName is whatever the caller knows: '' (nothing chosen, so
   the default), a config entry name (the CLI's --provider), or an
   ILLMProvider.GetName (a kind such as 'anthropic'). It matches when it
   equals the default provider's entry name or its kind, case-insensitive;
   otherwise '' comes back and the caller keeps its own model. *)
function BackgroundModelOn(Cfg: TConfig; const ActiveProviderName: string): string;
{ Preferred when non-blank, else Fallback. The one-liner every caller of
  BackgroundModelFor writes. }
function ModelOr(const Preferred, Fallback: string): string;

(* Profile-aware overload (PR #291). When ProfileOverride is non-empty,
   apply the named profile (and its _inherits ancestors) BEFORE the
   operator's config.json. Empty string -> selection precedence:
     1. PASCLAW_PROFILE env var
     2. "profile" field inside config.json
     3. None -- behave exactly like LoadConfig() does today.
   Profile fields layer on top of TConfig.Create defaults; the
   operator's config.json fields layer on top of the profile so
   explicit config-json choices always win. See PasClaw.Config.Profile
   for the catalogue and inheritance semantics. *)
function LoadConfig(const ProfileOverride: string): TConfig; overload;
(* LoadConfig's result -- profile layers, ${VAR} markers resolved, then
   config.json -- without its process-global side effects
   (ApplyConfigGlobals). For a running process that wants to look at the
   configuration as it now stands on disk without changing how it itself
   runs: the gateway's /v1/doctor. *)
function LoadConfigNoGlobals(const ProfileOverride: string): TConfig;
procedure SaveConfig(C: TConfig);

{ Propagate the process-global mirrors of config-derived flags
  (promptware on/off, reversible condensation, OTel, gateway-token env
  override) from C. LoadConfig calls this in its finally so every CLI /
  TUI / gateway entry point stays in sync. Exposed so code-driven embedders
  that build a TConfig without LoadConfig (TPasClawAgent/TPasClawServer with
  LoadConfigFromDisk = False) -- or that mutate Config after load -- can sync
  the same globals before the first run. Idempotent. }
procedure ApplyConfigGlobals(C: TConfig);

{ Thread-scoped "active config" override for tool handlers.

  Several built-in tools (web_search, send_message, memory, kb) resolve
  their settings by calling LoadConfig themselves on each invocation, which
  reads ~/.pasclaw/config.json + env + profile. That's deliberate for the
  CLI / bare gateway (it picks up live config.json edits mid-session), but
  it means an embedder that built its config in code (TPasClawAgent with
  LoadConfigFromDisk = False) would have its in-memory Config ignored by
  those tools.

  Mechanism: TToolLoopConfig carries an ActiveConfig; RunToolLoop's
  DispatchOneToolCall calls SetActiveConfig(Cfg.ActiveConfig) around each
  tool call. Tool handlers call LoadEffectiveConfig instead of LoadConfig:
  when the override is set it returns a fresh deep COPY of it (callers keep
  their `Cfg.Free` ownership; later mutations are picked up); when nil it
  falls back to LoadConfig, preserving disk hot-reload exactly.

  The slot is a threadvar, NOT a process global: tool dispatch happens on the
  loop thread and on parallel worker threads, and one TPasClawAgent + one
  TPasClawServer may run loops concurrently -- a single global would let them
  read each other's config. Setting it around each dispatch (and clearing
  after) keeps it scoped to exactly that thread + call. The reference is
  borrowed, not owned. }
procedure SetActiveConfig(C: TConfig);
function  LoadEffectiveConfig: TConfig;

{ The process-wide mirror of max_iterations_wrapup, which the tool loop
  reads when a turn reaches its step limit. Lives here, not in the loop's
  unit, because that unit uses this one. True until a loaded config says
  otherwise. }
procedure SetLimitWrapUpEnabled(AEnabled: Boolean);
function  LimitWrapUpEnabled: Boolean;

{ The process-wide mirrors of repeat_read_skip and read_streak_nudge, for
  a tool loop run without an in-memory config. True and 10 until a loaded
  config says otherwise. }
procedure SetRepeatReadSkipEnabled(AEnabled: Boolean);
function  RepeatReadSkipEnabled: Boolean;
procedure SetReadStreakNudgeDefault(N: Integer);
function  ReadStreakNudgeDefault: Integer;

const
  { The most max_iterations may ask for. }
  MaxIterationsCeiling = 1000;

{ The step limit a surface runs with: its command-line flag when one was
  given (FlagSet), else config's max_iterations when that is set (> 0),
  else the surface's own BuiltIn default. Never below 1. }
function ResolveMaxIterations(FlagSet: Boolean; FlagValue, ConfigValue,
  BuiltIn: Integer): Integer;

{ Is V a max_iterations a save may store? 0 (use the defaults) or
  1..MaxIterationsCeiling. }
function ValidMaxIterations(V: Int64): Boolean;

const
  { Placeholder the gateway's read-only /v1/config substitutes for any
    populated secret (providers[].api_key, mcp_servers[].env,
    gateway.token) so the web UI can show "set vs unset" without leaking
    the value. A write that sends this placeholder back means "keep the
    existing secret"; any other value sets a new one. Shared so the mask
    (GET) and the unmask-merge (PUT) can never drift. }
  MaskedSecretPlaceholder = '•••';

(* Merge an edited config body (as the web UI's Settings editor PUTs it,
   with secrets still showing MaskedSecretPlaceholder) onto the current
   on-disk config, restoring any masked secret from CurrentJSON so the
   client can SET secrets without ever VIEWING them: a field left at the
   placeholder keeps the server's value; any other value overwrites it.
   Restores every field MaskConfigSecretsJSON masks: providers[].api_key,
   mcp_servers[].env, channels[].target and decision_models.backends[].
   api_key (matched by name), crons[].channel_target (matched by id),
   diagnostics.otel.headers (matched by header name), gateway.token,
   web_search.api_key and tts.replicate_api_key. Returns the merged JSON; raises on unparseable
   input. Exposed for tests. *)
function RestoreMaskedConfigSecrets(const EditedJSON, CurrentJSON: string): string;

(* An HTTP MCP server's args are its Authorization header value, sent as
   is ("Bearer r8_..."): `pasclaw mcp install` writes the token there. The
   scheme word stays and the credential becomes MaskedSecretPlaceholder
   ("Bearer •••"); a ${VAR} marker is shown as it is (not a secret). A
   stdio server's args are its command line and come back unchanged. *)
function MaskMCPArgs(const Cmd, Args: string): string;

(* The read side of the same contract: a config JSON with every populated
   secret -- providers[].api_key, mcp_servers[].env, gateway.token,
   web_search.api_key, tts.replicate_api_key, decision_models.backends[].
   api_key, channels[].target, crons[].channel_target and the values of diagnostics.otel.
   headers -- replaced by MaskedSecretPlaceholder, and nothing
   else changed. What the gateway's GET /v1/config serves, and what
   `pasclaw backup` puts in the archive as config.redacted.json: enough to
   rebuild a machine from, never enough to leak from. Returns '' when the
   input does not parse. *)
function MaskConfigSecretsJSON(const JSON: string): string;

(*  Effective gateway bearer token. Returns the env-var override
    when $PASCLAW_GATEWAY_TOKEN or $OPENCLAW_GATEWAY_TOKEN is set
    (PASCLAW_ wins when both are set), else C.Gateway.Token from
    the parsed config file -- '' when that is a `${VAR}` marker whose
    env var is not set. An unset token is no token, not the marker's
    text: the DigitalOcean template's "${PASCLAW_GATEWAY_TOKEN}" is in
    the public repository, and as a token it let anyone in. Distinct from C.Gateway.Token so that
    env-only secrets don't leak into the persisted config via the
    SaveConfig -> ToJSON round-trip a config-mutating command
    (auth, model, skills install, ...) would otherwise force on
    every restart. Codex P2 on PR #246.

    OPENCLAW_GATEWAY_TOKEN is honoured as an alias so an
    operator's existing openclaw .env file ports verbatim --
    openclaw uses that name; PasClaw's own convention is the
    PASCLAW_ prefix, but accepting both costs nothing.

    The gateway middleware uses this getter; ToJSON / SaveConfig
    serialise only C.Gateway.Token (never the env value). *)
function GetEffectiveGatewayToken(const C: TConfig): string;

(*  DescribeGatewayAuthState -- one-line summary of the gateway's
    bearer-token auth state, intended for a single LogInfo at
    gateway startup. Helps operators diagnose the typical
    misconfigurations from the deploy logs without a console
    exec into the container.

    Possible outputs (always exactly one line, no token value):

      gateway: bearer-token auth ENABLED (source=env, token len=64, prefix=ab12...)
      gateway: bearer-token auth ENABLED (source=config.json, token len=64, prefix=ab12...)
      gateway: bearer-token auth DISABLED -- gateway.token is ${PASCLAW_GATEWAY_TOKEN} and that env var is not set; ...
      gateway: bearer-token auth DISABLED -- no token configured; ...

    What follows "DISABLED" depends on BindAddr, the address the gateway
    listens on: on a loopback one, local clients use the API; on any
    other (0.0.0.0, a LAN or public address), so does every client that
    can reach it -- the line says so, shell and files included. '' is
    an unknown address and gets the loopback wording.

    The marker case is the typo trap: an operator sets
    PASCAL_GATEWAY_TOKEN (no W) in the platform's env-var UI, and
    the marker resolves to nothing. It says which variable to set,
    so the operator who meant to have a token sees why they do not.

    The prefix is the first 4 chars of the token + `...` -- enough
    for the operator to visually match against the token they pasted
    into their secret manager, not enough to enable a brute force
    against the remaining bytes (16 bits of guessing for a hex
    token, and the token is presumed long). Suppressed for tokens
    shorter than 8 chars (we log `prefix=<short>` instead -- a 4-byte
    prefix of a 6-byte token leaks too much). *)
function DescribeGatewayAuthState(const C: TConfig;
                                  const BindAddr: string = ''): string;

(*  NoTokenExposure -- what a token-less gateway listening on BindAddr is
    open to, as one clause for a log line or a banner. *)
function NoTokenExposure(const BindAddr: string): string;

(*  GatewayAuthState -- which auth posture the gateway is actually in.
    Callers use it to pick the log LEVEL and the banner wording:

      gasRequired  a real token is set; clients must present it.
      gasOpen      no token (none configured, or a `${VAR}` marker whose
                   env var is not set): no bearer is asked for; only web
                   pages from other sites, and DNS-rebound names, are
                   refused (PasClaw.Gateway.Auth.LocalRequestRefusal). *)
type
  TGatewayAuthState = (gasRequired, gasOpen);

function GatewayAuthState(const C: TConfig): TGatewayAuthState;

(*  ExpandEnvVarsInJSON -- raw-text ${VAR_NAME} substitution applied
    to the JSON config body BEFORE TConfig.FromJSON parses it.
    Matches openclaw's `${...}` template-substitution feature so an
    operator can keep secrets out of `config.json` without using
    the dedicated `PASCLAW_GATEWAY_TOKEN` env var:

      "providers": [
        { "name": "anthropic", "api_key": "${ANTHROPIC_API_KEY}" }
      ]

    Pattern: `${[A-Z_][A-Z0-9_]*}` (uppercase only, matching openclaw).
    On a match we GetEnvironmentVariable the name and splice the value
    in -- JSON-escaping any `"`, `\`, or control byte so the result
    stays valid JSON regardless of the env value's contents. When the
    env var is unset (or set but empty), the literal `${VAR_NAME}` is
    left in place so an operator reading config back can diagnose by
    seeing the unresolved marker. No escape sequence for a literal
    `${UPPER}` value in v1; the workaround is downcasing one letter
    so the pattern doesn't match, or use the dedicated PASCLAW_* env
    var path that doesn't go through string substitution at all.

    Applied at LoadConfig only -- embedders constructing TConfig from
    a hand-crafted JSON string and calling FromJSON directly do their
    own env wiring. Exposed in the interface so the test can pin
    the expansion contract without driving LoadConfig itself. *)
function ExpandEnvVarsInJSON(const Body: string): string;

function FormatVersion: string;
function FormatBuildInfo: string;

{ Default weights for the auto-router's structural complexity score. Length
  dominates; lexical/structural signals are deliberately modest (see
  TRouterWeights). Used by SetDefaults and as the fallback when a TConfig is
  built without defaults. }
function DefaultAutoRouterWeights: TRouterWeights;

(* Fold the operator's prompt_cache config into a TChatOptions that
   was just initialised from DefaultChatOptions. Call this at every
   config-backed site that builds chat options (CLI, channels, gateway,
   TUI, embedder TPasClawAgent) so `prompt_cache.enabled: false` in
   config.json reliably turns caching off on every code path -- not
   just `pasclaw agent`. (Codex P2 on PR #118: opt-out was only wired
   through Cmd.Agent.BuildLoopConfig.) Library-level DefaultChatOptions
   stays default-on so embedders who never build a TConfig still get
   the feature; passing a TPromptCacheConfig from a loaded TConfig is
   what makes operator-disable stick. *)
procedure ApplyPromptCacheConfig(var Opts: TChatOptions; const PC: TPromptCacheConfig);

(* Give a MAIN agent loop's options the configured thinking level
   (config.json's "thinking", as last loaded or saved: ConfiguredThinkingLevel).
   Called where a chat turn's, an agent's or a subagent's options are made,
   next to ApplyPromptCacheConfig. Not called for background work
   (compaction, pruning, the advisor, distilling, routing, the heartbeat),
   which keeps DefaultChatOptions' empty level whatever the setting. A
   level the caller already chose for this turn (a request's own, --thinking)
   is set after this and wins. *)
procedure ApplyThinkingConfig(var Opts: TChatOptions);

implementation

uses
  StrUtils,                   { IndexStr -- shell_backend enum parsing }
  PasClaw.Utils,
  PasClaw.JSON,
  PasClaw.Config.Profile,     { ResolveProfileBodies / ExtractProfileField -- PR #291 }
  PasClaw.Logger,             { LogWarn / LogInfo on the profile-apply path }
  PasClaw.Platform,           { SetShellToolTimeoutMs -- the tool shells' default }
  PasClaw.Tools.CodeLang,     { execute_code.default_lang -- NormalizeCodeLang, the global }
  PasClaw.Sounds,             { SoundStyleCanonical -- sounds.style, its older name too }
  PasClaw.Promptware,         { LoadConfig propagates promptware_enabled --
                                see the comment inside LoadConfig }
  PasClaw.Tools.OutputCache,  { LoadConfig propagates condense_reversible
                                via SetCondenseReversible -- same pattern }
  PasClaw.Memory.Rerank.Serve, { LoadConfig propagates rerank_model +
                                rerank_search_enabled -- same pattern. Its
                                dep cone (LocalVector + onnxruntime) never
                                imports PasClaw.Config, so no cycle. }
  PasClaw.Otel;               { LoadConfig calls InitOtelFromConfig so
                                env-var overrides (OTEL_EXPORTER_OTLP_ENDPOINT)
                                + the diagnostics.otel.* block in config.json
                                both take effect at the same single chokepoint
                                every entry point already passes through. }

var
  { Env-var-sourced gateway bearer token, kept SEPARATE from
    TConfig.Gateway.Token so a config-mutating command (auth,
    model, skills install, ...) doing LoadConfig -> SaveConfig
    can't accidentally persist a deployment secret into
    config.json. Set by LoadConfig at startup (from
    $PASCLAW_GATEWAY_TOKEN, or $OPENCLAW_GATEWAY_TOKEN for
    openclaw-compat); read by GetEffectiveGatewayToken which is
    what the middleware actually checks against. Empty when
    neither env var is set -- the middleware then falls back to
    C.Gateway.Token. }
  GEnvGatewayToken: string = '';

  { Last profile state announced on the log, so repeated LoadConfig
    calls during one boot don't repeat the same line. See the guard in
    LoadConfig. -1 layers means "nothing announced yet", which is
    distinct from a real profile that resolved to zero layers. }
  GLoggedProfile:       string  = '';
  GLoggedProfileLayers: Integer = -1;

procedure ApplyPromptCacheConfig(var Opts: TChatOptions; const PC: TPromptCacheConfig);
begin
  Opts.CacheEnabled := PC.Enabled;
  Opts.CacheTTL     := PC.TTL;
end;

procedure ApplyThinkingConfig(var Opts: TChatOptions);
begin
  Opts.ThinkingLevel := ConfiguredThinkingLevel;
end;

function DefaultAutoRouterWeights: TRouterWeights;
begin
  { Length dominates: ~250 tokens of prose pushes the linear sum to +1.0
    (score ~0.73) on its own. Code fences / headings / hard keywords nudge
    up; easy keywords nudge down; Bias keeps a bare short message comfortably
    under the 0.5 threshold so trivial turns route. These are starting points
    meant to be hand-tuned against the score readout, not trained constants. }
  Result.Tokens       := 0.004;
  Result.CodeFence    := 0.80;
  Result.ListItem     := 0.15;
  Result.Heading      := 0.30;
  Result.HardKeyword  := 1.20;
  Result.EasyKeyword  := 1.00;
  Result.WriteRunTool := 0.50;
  Result.Bias         := -0.60;
  Result.Threshold    := 0.50;
end;

constructor TConfig.Create;
begin
  inherited Create;
  DefaultProvider := 'anthropic';
  DefaultModel    := 'claude-opus-4-7';
  Gateway.LogLevel := 'info';
  Gateway.BindAddr := '127.0.0.1';
  Gateway.Port     := 8088;
  Gateway.MCPAskAgent := True;
  Gateway.MaxImageBytes := DefaultGatewayMaxImageBytes;
  Gateway.MaxImages     := DefaultGatewayMaxImages;
  Gateway.Token    := '';
  { OpenTelemetry diagnostics defaults: off, but pre-populated with
    the OTel Collector localhost address so flipping enabled=true is
    a one-key change. Sampling at 1.0 (trace every turn) is the right
    default for the small-scale deployments PasClaw targets; turn
    down for high-volume gateways. }
  Diagnostics.Otel.Enabled     := False;
  Diagnostics.Otel.Endpoint    := 'http://localhost:4318';
  Diagnostics.Otel.Protocol    := 'http/json';
  Diagnostics.Otel.ServiceName := 'pasclaw';
  Diagnostics.Otel.SampleRate  := 1.0;
  Diagnostics.Otel.Traces      := True;
  Diagnostics.Otel.Metrics     := False;
  Diagnostics.Otel.Logs        := False;
  { Sandbox defaults: workspace boundary OFF for backwards compat
    (existing configs do not have a sandbox section), shell denylist
    ON because it's a strict safety upgrade over the previous
    six-substring check and no legitimate use ever passed it. Flip
    RestrictToWorkspace to True in config.json to lock the FS tools
    down to a chosen directory. }
  Sandbox.RestrictToWorkspace       := False;
  Sandbox.AllowReadOutsideWorkspace := False;
  Sandbox.Workspace                 := '';
  Sandbox.ShellDenyEnabled          := True;
  Sandbox.BlockPrivateNetworks      := True;
  WebSearch.Provider   := '';   { empty = duckduckgo fallback }
  WebSearch.APIKey     := '';
  WebSearch.BaseURL    := '';
  WebSearch.MaxResults := 5;
  ComputerUse.Enabled      := False;  { off by default: the real screen, pointer and keyboard }
  ComputerUse.Control      := False;  { enabled alone is read-only }
  ComputerUse.QuietMs      := 1500;
  ComputerUse.MaxImageEdge := 1568;
  ComputerUse.AttachImages := True;
  ComputerUse.TakeoverPx   := 16;
  ComputerUse.KeepImages   := 2;
  ComputerUse.Takeover     := True;
  ComputerUse.Pointer      := True;
  ComputerUse.CornerStop   := True;
  Sounds.Style        := 'tones';
  Sounds.Volume       := 60;
  Sounds.OnReply      := True;
  Sounds.OnAsk        := True;
  Sounds.OnFailed     := True;
  Sounds.OnBackground := True;
  TTS.Engine           := '';
  TTS.Voice            := '';
  TTS.ReplicateAPIKey  := '';
  TTS.ReplicateBaseURL := '';
  TTS.WindowsVoice     := '';
  TTS.SherpaVoice      := '';
  TTS.DarianVoice      := '';
  TTS.Wyoming          := '';
  TTS.WyomingVoice     := '';
  TTS.ReplicateModel   := '';
  TTS.ReplicateVia     := '';
  TTS.GeminiModel      := '';
  TTS.GeminiVoice      := '';
  TTS.Live             := '';
  TTS.LiveModel        := '';
  TTS.OpenAIBaseURL    := '';
  TTS.OpenAIAPIKey     := '';
  TTS.OpenAIModel      := '';
  TTS.OpenAIVoice      := '';
  STT.Engine           := '';
  STT.Model            := '';
  STT.SherpaModel      := '';
  STT.Wyoming          := '';
  STT.GeminiModel      := '';
  STT.Language         := '';
  PromptCache.Enabled  := True;  { default-on; see TPromptCacheConfig comment }
  PromptSuggestions.Enabled          := True;
  PromptSuggestions.Context          := 'auto';
  PromptSuggestions.History          := 10;
  PromptSuggestions.MaxSessionTokens := 50000;
  PromptCache.TTL      := '1h';  { 1h cache hits well across back-to-back runs (bench/swe/results/ablation.md). 5m was the historical default; 1h is one of the six zero-prompt-cost behavioral toggles the bench identified as a free upgrade. }
  VaultToolsEnabled    := False; { off by default per the bench-grounded "stock = lean-edit shape" verdict (bench/swe/README.md). Vault entries are never called across the bench's 45+ cells -- the model has them as training data. Onboarding asks (default Y for operators who DO use the vault). }
  ProfileName          := '';    { filled in by LoadConfig once a profile's layers apply }
  ProviderRetryAttempts  := 2;    { matches StreamReliability.EmptyRetryAttempts }
  ProviderRetryBackoffMs := 750;  { doubles per attempt: 750, 1500; a longer wait the provider asks for wins }
  ProviderRetryMaxWaitMs := 60000; { a per-minute limit's wait, not a daily quota's }
  ProviderTimeoutSec := DefaultProviderTimeoutSeconds;
  Thinking             := '';    { "default": the provider decides, as before the key }
  MaxIterationsWrapUp    := True;  { one closing summary call at the step limit }
  RepeatReadSkip         := True;  { a repeat read of unchanged lines gets a note }
  ReadStreakNudge        := 10;    { read-only calls in a row before the note }
  MaxIterations          := 0;     { each surface's own default }
  WebFetchEnabled      := True;  { on by default: the tool clearly documents that it returns readable plain text (HTML tags stripped, entities decoded) capped at max_chars (default 50000, save_to bypasses), so the model knows what it gets -- and a "read this URL" task shouldn't have to fall back to hand-rolled shell curl + HTML scraping. Also enables memory_fetch (RegisterMemoryFetchTool is gated on EnableWebFetch in NewBuiltinRegistry). Onboarding asks; operators wanting no outbound HTTP from the agent set web_fetch_enabled: false. }
  FastModel            := '';    { empty = resolve one; see TConfig.FastModel }
  CronToolEnabled      := False; { off by default -- model-scheduled background jobs are an opt-in autonomy step (runs existing skills only). }
  DesktopToolsEnabled  := False; { off by default -- see the field comment: the desktop works without it. }
  AgentToolsEnabled    := False; { off by default -- standing agents are an opt-in autonomy step. }
  TeamsClaimLeaseMinutes := 120;
  ContextWindow        := 0;     { 0 = unknown: compaction asks the provider's model list, else uses 80K; the context breakdown draws against the threshold }
  RelayWaitTimeoutMs   := 0;     { 0 = use the Pascal-side RelayDefaultWaitTimeoutMs (5 min). Operators set higher for flaky workers, lower for fast fallback. }
  MCPCompactResults := True;  { on by default: the conversion is refused unless the result is rectangular, all-scalar and genuinely shorter, so the failure mode is "no change" rather than a mangled result. Flip off if a server's rows must reach the model as literal JSON. }
  { Compaction defaults MUST match DefaultCompactOptions in
    PasClaw.Agent.Compact -- these are what the call sites pass when
    the config block is absent, and two disagreeing defaults would
    mean behaviour depends on which path built the options. Asserted
    by compact_tests. }
  Compaction.Enabled            := True;
  Compaction.ThresholdTokens    := 0;      { auto: from the model's window }
  Compaction.RetainBudgetTokens := 20000;
  Compaction.KeepRecentTurns    := 8;
  Compaction.SummaryBudget      := 800;
  { Prune defaults MUST match DefaultPruneOptions in PasClaw.Agent.Prune,
    for the same reason the compaction ones must -- asserted by
    prune_tests. }
  Prune.Enabled            := False;
  Prune.ThresholdTokens    := 60000;
  Prune.ProtectTailTokens  := 20000;
  Prune.MinCandidateTokens := 400;
  Prune.PreviewChars       := 400;
  Prune.MinIterations      := 8;
  PlanModel                := '';   { empty = the main model }
  MCPProgressiveDisclosure := True;  { on by default -- fat catalogs (Replicate MCP ~50 tools, GitHub MCP ~50+) make lazy reveal the right floor. The prompt cost of every MCP schema every turn dominates the bill on turns that touch zero MCP tools; tool_search loads schemas on demand at a one-turn cost per first-use. Operators with tiny catalogs flip off via onboarding (default N) or hand-edit if the +1 turn isn't worth the savings. Mirrors Claude Code's ToolSearch pattern. No-op when no MCP servers are configured. }
  BuiltinProgressiveDisclosure := True;  { see the field comment -- 13 KB/request on the gateway profile }
  RenderMarkdown       := True;  { on by default for terminal surfaces; cmd/serve flips off }
  SubagentsEnabled     := True;  { on by default -- a built-in general-purpose subagent makes `spawn` available with no config. }
  ToolOutputCap        := DefaultToolOutputCap; { on by default -- an uncapped tool result rides in history for the whole turn and was the top context-growth driver (bench/agentloop: 100 KB read -> >100 KB request bodies). tool_output_get recovers the full text; operators opt out with tool_output_cap: 0. }
  StatsCollectionEnabled := True;  { on by default -- zero prompt cost, useful for diagnosing turn-count regressions. Onboarding can flip off for privacy-conscious operators. }
  CheckpointsEnabled     := True;  { on by default -- zero prompt cost, prevents lost work on multi-edit sessions. }
  MemoryDistillEnabled   := False; { opt-in: ~one extra LLM call per turn. }
  WorkflowsEnabled       := True;  { on: tools are inert until a workflow is saved. }
  WorkflowsAutoApprove   := False; { agent-saved workflows wait for the operator }
  DatabaseJSON           := '';    { no db_* connections until a "database" section is added. }
  DatabaseRawJSON        := '';    { pre-expansion "database" section, for save. }
  GuideRawJSON           := '';    { config.json's own "guide" section, for save. }
  MemoryFactsBudget      := 2000;  { ~30 facts injected wholesale when distill on. }
  MemoryCoreBudgetBytes  := 16384; { per always-injected memory file; 0 = uncapped. }
  BackgroundModel        := '';    { empty = fast_model, then the main model. }
  SessionsCleanupDays            := 0;
  Maintenance.Auto               := True;
  Maintenance.At                 := DefaultMaintenanceAt;
  Maintenance.KeepSupersededDays := 30;
  Maintenance.UnusedSkillDays    := 30;
  Maintenance.ChatImagesDays     := 1;
  Maintenance.Review             := False;
  Maintenance.Backup             := False;
  Backup.Dir         := '';        { empty = <home>/backups }
  Backup.KeepDaily   := 7;
  Backup.KeepWeekly  := 4;
  Backup.KeepMonthly := 6;
  Backup.IncludeSecrets := True;   { see the field comment: a backup should restore the integrations too }
  Verification.ScenariosDir := '';  { off until the operator points at a scenarios dir }
  Verification.MaxRounds    := 2;
  Guide := DefaultGuideConfig;      { off; the `guided` profile turns it on }
  DecisionModels.RequireBench := True;  { a backend is used only where a bench showed it helps }
  ShellTimeoutSec        := 600;   { ten minutes; long enough for a build, short enough to notice }
  ExecuteCodeDefaultLang := 'auto';
  MCPCodeModeDefault     := True;  { MCP tools are script-callable by default; see TMCPServer.CodeMode }
  BackgroundJobsMax      := 6;     { subagents + background shells, per coordinator }
  SetLength(Permissions, 0);       { no rules: the older gates alone, as before }
  PermissionsAskTimeoutSec := 300; { five minutes to answer an ask; then deny }
  PermissionsAskBefore := abImportant;
  Worktree.Enabled   := True;      { worktree_* tools + spawn worktree:"<branch>" }
  Worktree.Directory := '';        { beside the repo: <repo>-worktrees/ }
  Cli.Attach         := 'off';     { the terminal runs its own loop unless asked }
  PromptCache.Warm   := False;     { keep-alive pings cost requests; opt in }
  SetLength(Instructions, 0);
  CheckpointsKeepLast    := 32;    { keep last 32 atomic edit checkpoints. }
  PromptwareEnabled      := True;  { on by default -- substring scan, effectively free. }
  OrientTaskAware        := False; { off by default -- whole-file MEMORY injection is the contract; opt in per-run with `pasclaw agent --orient` or "orient_task_aware":true. }
  CondenseReversible     := False; { off by default -- raw tool output preserved verbatim. Onboarding asks (default N). Flipped from on-by-default in PR #289 so a fresh deploy doesn't silently rewrite ls/grep output behind the operator's back. }
  { HashlineEnabled gates fs_edit_hashline ONLY (PR #314 split the
    previous bundled gate -- fs_grep registers unconditionally).

    Default True everywhere. The bench (bench/swe/README.md) found
    that smaller models (Haiku-class) mis-author fs_edit_hashline's
    anchor/payload format and burn turns recovering; those operators
    opt out via onboarding's PromptHashline (default Y) or the
    --no-hashline CLI flag. Big-model operators (Opus / Sonnet /
    GPT-4) use the tool correctly, and they're the majority case
    pasclaw is tuned for. CLI flag OR config off = drop the
    fs_edit_hashline registration. }
  HashlineEnabled        := True;
  Heartbeat.Enabled      := False; { opt-in via onboarding; off by default. }
  Heartbeat.IntervalMins := 30;
  Heartbeat.ContentPath  := '';    { empty -> default workspace/heartbeat.md at load time }
  Heartbeat.Channel      := '';
  ShellBackend           := sbLocal;
  ShellBackendDocker.Image      := DefaultDockerShellImage;
  ShellBackendDocker.Network    := 'bridge';
  ShellBackendDocker.User       := '';
  ShellBackendDocker.Privileged := False;
  SetLength(Channels, 0);          { no channels -> send_message tool not registered. }
  AutoRouter.Enabled        := True;   { on by default -- routes easy turns to the cheap model when EasyProvider/Model are configured. Zero prompt cost; no effect unless multi-tier provider config is set. }
  AutoRouter.EasyProvider   := '';
  AutoRouter.EasyModel      := '';
  AutoRouter.EasyMaxTokens  := 500;
  AutoRouter.Weights        := DefaultAutoRouterWeights;
  { Self-improving skills: distiller on by default (zero prompt cost,
    post-turn pass produces staged drafts under workspace/skills/.pending/).
    The three other switches (self_manage / progressive_disclosure /
    auto_approve) remain opt-in -- each adds tool registrations or
    skips operator review. See TSelfImprovingSkillsConfig. }
  SelfImprovingSkills.SelfManage            := False;
  SelfImprovingSkills.ProgressiveDisclosure := False;
  SelfImprovingSkills.AutoApprove           := False;
  SetLength(SelfImprovingSkills.GuardDeny, 0);
  SelfImprovingSkills.Distiller.Enabled      := True;
  SelfImprovingSkills.Distiller.MinToolCalls := 5;
  SelfImprovingSkills.Distiller.Model        := '';
  Profile := '';   { PR #291: empty == no persisted profile selection }
  VectorSearchEnabled  := True;  { on by default; onboarding asks (default Y) -- see TConfig comment }
  RerankSearchEnabled  := False; { opt-in: needs the reranker model provisioned }
  RerankModel          := '';    { empty == built-in default (ms-marco-minilm) }
  RerankBackend        := 'auto';{ local if provisioned, else the chat model }
  AnthropicServerTools.WebSearch        := False;
  AnthropicServerTools.WebSearchMaxUses := 0;
  AnthropicServerTools.WebFetch         := False;
  AnthropicServerTools.WebFetchMaxUses  := 0;
  { Default-on: OpenAI's web_search_options is silently ignored on
    every non-search-capable model (gpt-4o, gpt-4o-mini, etc.) and
    on third-party OpenAI-compatible endpoints (Groq, OpenRouter,
    vLLM, Ollama), so leaving it on costs nothing there. Operators
    who pick gpt-5-search-api as their model get server-side search
    "for free" with no extra config step. Flip to False in
    config.json to suppress emitting the field entirely. }
  OpenAIServerTools.WebSearch           := True;
  { Default-on for the same reason as OpenAI's web_search: most
    Gemini operators want grounding and the catalog default model
    (gemini-3.5-flash) accepts the field. See the type comment for
    the model-compat caveat. }
  GeminiServerTools.GoogleSearch        := True;
  Advisor.Provider        := '';
  Advisor.Model           := '';   { off until a model is named }
  Advisor.MaxCallsPerTurn := AdvisorDefaultMaxCallsPerTurn;
  Advisor.MaxContextChars := AdvisorDefaultMaxContextChars;
  { Stream reliability defaults match the UltraCode-Shim shipping
    config -- conservative enough that operators on healthy
    backends never notice, aggressive enough to recover the
    common brownout cases (Together / OpenRouter route hiccups,
    DeepSeek thinking-token overflow). }
  StreamReliability.EmptyRetryAttempts    := 2;
  StreamReliability.EmptyRetryBackoffMs   := 750;
  StreamReliability.StreamIdleTimeoutMs   := 150 * 1000;
  StreamReliability.ToolCallRepairEnabled := True;
end;

function ProviderToJSON(const P: TProviderConfig): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr('name',     P.Name);
  Result.PutStr('kind',     P.Kind);
  Result.PutStr('api_base', P.APIBase);
  Result.PutStr('api_key',  P.APIKey);
  Result.PutStr('model',    P.Model);
end;

(* Default is the value of mcp_codemode_default at save time, so a
   server that simply follows the default writes no `codemode` key at
   all and keeps following it. Emitting it unconditionally FROZE the
   value: a record created by `mcp add` / `mcp install` / onboarding is
   zero-initialised, so every supported setup flow persisted
   "codemode": false and pinned that server to classic exposure no
   matter what mcp_codemode_default said afterwards. (Codex P1 on #609.)

   This also matches how the rest of this file serialises -- a setting
   left at its default is omitted rather than written out. *)
function MCPToJSON(const M: TMCPServer; CodeModeDefault: Boolean): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr ('name',    M.Name);
  Result.PutStr ('cmd',     M.Cmd);
  Result.PutStr ('args',    M.Args);
  Result.PutStr ('env',     M.Env);
  Result.PutBool('enabled', M.Enabled);
  if M.CodeMode <> CodeModeDefault then
    Result.PutBool('codemode', M.CodeMode);
end;

function CronToJSON(const C: TCronEntry): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr ('id',      C.Id);
  Result.PutStr ('spec',    C.Spec);
  Result.PutStr ('skill',   C.Skill);
  Result.PutStr ('args',    C.Args);
  Result.PutBool('enabled', C.Enabled);
  if C.ChannelKind   <> '' then Result.PutStr('channel_kind',   C.ChannelKind);
  if C.ChannelTarget <> '' then Result.PutStr('channel_target', C.ChannelTarget);
  if C.Workspace     <> '' then Result.PutStr('workspace',      C.Workspace);
end;

function SkillToJSON(const S: TSkillEntry): TJsonObject;
begin
  Result := TJsonObject.Create;
  Result.PutStr ('name',    S.Name);
  Result.PutStr ('source',  S.Source);
  Result.PutBool('enabled', S.Enabled);
end;

function SubagentToJSON(const S: TSubagentSpec): TJsonObject;
var
  ToolsArr: TJsonArray;
  i: Integer;
begin
  Result := TJsonObject.Create;
  Result.PutStr('name',          S.Name);
  Result.PutStr('description',   S.Description);
  Result.PutStr('system_prompt', S.SystemPrompt);
  if Length(S.Tools) > 0 then
  begin
    ToolsArr := TJsonArray.Create;
    for i := 0 to High(S.Tools) do
      ToolsArr.AddStr(S.Tools[i]);
    Result.PutArray('tools', ToolsArr);
  end;
  if S.Model <> '' then Result.PutStr('model', S.Model);
  if S.MaxIter > 0 then Result.PutInt('max_iterations', S.MaxIter);
  if S.Mode <> '' then Result.PutStr('mode', S.Mode);
  if S.Report = 'off' then Result.PutBool('report', False);
  if S.Persona <> '' then Result.PutStr('persona', S.Persona);
end;

function SameRouterWeights(const A, B: TRouterWeights): Boolean;
begin
  Result := (A.Tokens = B.Tokens) and (A.CodeFence = B.CodeFence)
        and (A.ListItem = B.ListItem) and (A.Heading = B.Heading)
        and (A.HardKeyword = B.HardKeyword) and (A.EasyKeyword = B.EasyKeyword)
        and (A.WriteRunTool = B.WriteRunTool) and (A.Bias = B.Bias)
        and (A.Threshold = B.Threshold);
end;

function AnyNonEmpty(const A: array of string): Boolean;
var
  i: Integer;
begin
  for i := Low(A) to High(A) do
    if A[i] <> '' then Exit(True);
  Result := False;
end;

{ A section object with nothing in it is left out of the file. }
function JsonHasKeys(O: TJsonObject): Boolean;
var
  K: TStringList;
begin
  K := O.Keys;
  try
    Result := K.Count > 0;
  finally
    K.Free;
  end;
end;

function TConfig.ToJSON: string;
var
  Root, Gw, Tmp, Tmp2, Diag, OtelHdrs, WTmp, DecItem: TJsonObject;
  Arr, FallbacksArr, HostsArr, DecArr: TJsonArray;
  i: Integer;
begin
  Root := TJsonObject.Create;
  try
    Root.PutStr('default_provider', DefaultProvider);
    Root.PutStr('default_model',    DefaultModel);
    { PR #291: persisted profile selection. Emit only when non-empty
      so a no-profile install stays tidy. SaveConfig from any
      config-mutating command preserves this verbatim. }
    if Profile <> '' then
      Root.PutStr('profile', Profile);
    if OnboardedAt <> '' then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutStr('done_at', OnboardedAt);
      if OnboardedBy <> '' then Tmp.PutStr('by', OnboardedBy);
      Root.PutObject('onboarding', Tmp);
    end;
    if Length(Fallbacks) > 0 then
    begin
      FallbacksArr := TJsonArray.Create;
      for i := 0 to High(Fallbacks) do
        FallbacksArr.AddStr(Fallbacks[i]);
      Root.PutArray('fallbacks', FallbacksArr);  { takes ownership; sets FallbacksArr := nil }
    end;
    { Per-fallback model overrides, parallel to fallbacks. Emit only when at
      least one entry is non-empty so configs without model overrides stay
      tidy. }
    if AnyNonEmpty(FallbackModels) then
    begin
      FallbacksArr := TJsonArray.Create;
      for i := 0 to High(FallbackModels) do
        FallbacksArr.AddStr(FallbackModels[i]);
      Root.PutArray('fallback_models', FallbacksArr);
    end;

    Gw := TJsonObject.Create;
    Gw.PutStr ('log_level', Gateway.LogLevel);
    Gw.PutStr ('bind_addr', Gateway.BindAddr);
    Gw.PutInt ('port',      Gateway.Port);
    if Gateway.Token <> '' then Gw.PutStr('token', Gateway.Token);
    if Length(Gateway.AllowedHosts) > 0 then
    begin
      HostsArr := TJsonArray.Create;
      for i := 0 to High(Gateway.AllowedHosts) do
        HostsArr.AddStr(Gateway.AllowedHosts[i]);
      Gw.PutArray('allowed_hosts', HostsArr);
    end;
    if not Gateway.MCPAskAgent then Gw.PutBool('mcp_ask_agent', False);
    if Gateway.MaxImageBytes <> DefaultGatewayMaxImageBytes then
      Gw.PutInt('max_image_bytes', Gateway.MaxImageBytes);
    if Gateway.MaxImages <> DefaultGatewayMaxImages then
      Gw.PutInt('max_images', Gateway.MaxImages);
    Root.PutObject('gateway', Gw);

    (* diagnostics.otel round-trip. Without this block, ANY command
       that calls SaveConfig after a LoadConfig (auth, model, mcp,
       skill updates) would rewrite config.json through ToJSON and
       silently drop the whole diagnostics tree. The user re-runs
       the agent expecting traces and gets nothing, with no error to
       tell them why. The shape mirrors the FromJSON parse block
       below 1-for-1 (same keys, same types, same headers nested
       object). Symmetric with the gateway / sandbox blocks above:
       always emitted, even at defaults, so a `pasclaw config show`
       round-trip is stable. *)
    Tmp := TJsonObject.Create;
    Tmp.PutBool ('enabled',     Diagnostics.Otel.Enabled);
    Tmp.PutStr  ('endpoint',    Diagnostics.Otel.Endpoint);
    Tmp.PutStr  ('protocol',    Diagnostics.Otel.Protocol);
    Tmp.PutStr  ('serviceName', Diagnostics.Otel.ServiceName);
    Tmp.PutFloat('sampleRate',  Diagnostics.Otel.SampleRate);
    Tmp.PutBool ('traces',      Diagnostics.Otel.Traces);
    Tmp.PutBool ('metrics',     Diagnostics.Otel.Metrics);
    Tmp.PutBool ('logs',        Diagnostics.Otel.Logs);
    if Length(Diagnostics.Otel.Headers) > 0 then
    begin
      OtelHdrs := TJsonObject.Create;
      for i := 0 to High(Diagnostics.Otel.Headers) do
        OtelHdrs.PutStr(Diagnostics.Otel.Headers[i].Name,
                        Diagnostics.Otel.Headers[i].Value);
      Tmp.PutObject('headers', OtelHdrs);
    end;
    Diag := TJsonObject.Create;
    Diag.PutObject('otel', Tmp);
    Root.PutObject('diagnostics', Diag);

    { Each sandbox field only when it differs from TConfig.Create's, as
      the flat keys do. Written whole, a saved file held every field at
      its default, and config.json wins over a profile: the security
      profile's sandbox never applied once PasClaw had saved the file. }
    Tmp := TJsonObject.Create;
    if Sandbox.RestrictToWorkspace then Tmp.PutBool('restrict_to_workspace', True);
    if Sandbox.AllowReadOutsideWorkspace then Tmp.PutBool('allow_read_outside_workspace', True);
    if Sandbox.Workspace <> '' then Tmp.PutStr('workspace', Sandbox.Workspace);
    if not Sandbox.ShellDenyEnabled then Tmp.PutBool('shell_deny_enabled', False);
    if not Sandbox.BlockPrivateNetworks then Tmp.PutBool('block_private_networks', False);
    if Length(Sandbox.AllowReadPaths) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Sandbox.AllowReadPaths)  do Arr.AddStr(Sandbox.AllowReadPaths[i]);
      Tmp.PutArray('allow_read_paths',  Arr);
    end;
    if Length(Sandbox.AllowWritePaths) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Sandbox.AllowWritePaths) do Arr.AddStr(Sandbox.AllowWritePaths[i]);
      Tmp.PutArray('allow_write_paths', Arr);
    end;
    if Length(Sandbox.CustomShellDeny) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Sandbox.CustomShellDeny) do Arr.AddStr(Sandbox.CustomShellDeny[i]);
      Tmp.PutArray('custom_shell_deny', Arr);
    end;
    if Length(Sandbox.ProtectedPaths) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Sandbox.ProtectedPaths) do Arr.AddStr(Sandbox.ProtectedPaths[i]);
      Tmp.PutArray('protected_paths', Arr);
    end;
    if JsonHasKeys(Tmp) then Root.PutObject('sandbox', Tmp) else FreeAndNil(Tmp);

    if (WebSearch.Provider <> '') or (WebSearch.APIKey <> '')
       or (WebSearch.BaseURL <> '') or (WebSearch.MaxResults <> 5) then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutStr('provider',    WebSearch.Provider);
      Tmp.PutStr('api_key',     WebSearch.APIKey);
      Tmp.PutStr('base_url',    WebSearch.BaseURL);
      Tmp.PutInt('max_results', WebSearch.MaxResults);
      Root.PutObject('web_search', Tmp);
    end;

    { computer_use: written only once something differs from the
      defaults, so an untouched config stays free of it. }
    if ComputerUse.Enabled or ComputerUse.Control or (ComputerUse.QuietMs <> 1500)
       or (ComputerUse.MaxImageEdge <> 1568) or (not ComputerUse.AttachImages)
       or (ComputerUse.TakeoverPx <> 16) or (ComputerUse.KeepImages <> 2)
       or (not ComputerUse.Takeover) or (not ComputerUse.Pointer)
       or (not ComputerUse.CornerStop) then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutBool('enabled',        ComputerUse.Enabled);
      Tmp.PutBool('control',        ComputerUse.Control);
      Tmp.PutInt ('quiet_ms',       ComputerUse.QuietMs);
      Tmp.PutInt ('max_image_edge', ComputerUse.MaxImageEdge);
      Tmp.PutBool('attach_images',  ComputerUse.AttachImages);
      if ComputerUse.TakeoverPx <> 16 then Tmp.PutInt('takeover_px', ComputerUse.TakeoverPx);
      if ComputerUse.KeepImages <> 2 then Tmp.PutInt('keep_images', ComputerUse.KeepImages);
      if not ComputerUse.Takeover then Tmp.PutBool('takeover', False);
      if not ComputerUse.Pointer then Tmp.PutBool('pointer', False);
      if not ComputerUse.CornerStop then Tmp.PutBool('corner_stop', False);
      Root.PutObject('computer_use', Tmp);
    end;

    if (TTS.Engine <> '') or (TTS.Voice <> '') or (TTS.ReplicateAPIKey <> '')
       or (TTS.ReplicateBaseURL <> '') or (TTS.WindowsVoice <> '')
       or (TTS.SherpaVoice <> '') or (TTS.DarianVoice <> '') or (TTS.Wyoming <> '') or (TTS.WyomingVoice <> '')
       or (TTS.ReplicateModel <> '') or (TTS.ReplicateVia <> '') or (TTS.GeminiModel <> '') or (TTS.GeminiVoice <> '')
       or (TTS.OpenAIBaseURL <> '') or (TTS.OpenAIAPIKey <> '') or (TTS.OpenAIModel <> '')
       or (TTS.OpenAIVoice <> '') or (TTS.Live <> '') or (TTS.LiveModel <> '') then
    begin
      Tmp := TJsonObject.Create;
      if TTS.Engine <> '' then Tmp.PutStr('engine', TTS.Engine);
      if TTS.Voice <> '' then Tmp.PutStr('voice', TTS.Voice);
      if TTS.ReplicateAPIKey <> '' then Tmp.PutStr('replicate_api_key', TTS.ReplicateAPIKey);
      if TTS.ReplicateBaseURL <> '' then Tmp.PutStr('replicate_base_url', TTS.ReplicateBaseURL);
      if TTS.WindowsVoice <> '' then Tmp.PutStr('windows_voice', TTS.WindowsVoice);
      if TTS.SherpaVoice <> '' then Tmp.PutStr('sherpa_voice', TTS.SherpaVoice);
      if TTS.DarianVoice <> '' then Tmp.PutStr('darian_voice', TTS.DarianVoice);
      if TTS.Wyoming <> '' then Tmp.PutStr('wyoming', TTS.Wyoming);
      if TTS.WyomingVoice <> '' then Tmp.PutStr('wyoming_voice', TTS.WyomingVoice);
      if TTS.ReplicateModel <> '' then Tmp.PutStr('replicate_model', TTS.ReplicateModel);
      if TTS.ReplicateVia <> '' then Tmp.PutStr('replicate_via', TTS.ReplicateVia);
      if TTS.GeminiModel <> '' then Tmp.PutStr('gemini_model', TTS.GeminiModel);
      if TTS.GeminiVoice <> '' then Tmp.PutStr('gemini_voice', TTS.GeminiVoice);
      if TTS.Live <> '' then Tmp.PutStr('live', TTS.Live);
      if TTS.LiveModel <> '' then Tmp.PutStr('live_model', TTS.LiveModel);
      if TTS.OpenAIBaseURL <> '' then Tmp.PutStr('openai_base_url', TTS.OpenAIBaseURL);
      if TTS.OpenAIAPIKey <> '' then Tmp.PutStr('openai_api_key', TTS.OpenAIAPIKey);
      if TTS.OpenAIModel <> '' then Tmp.PutStr('openai_model', TTS.OpenAIModel);
      if TTS.OpenAIVoice <> '' then Tmp.PutStr('openai_voice', TTS.OpenAIVoice);
      Root.PutObject('tts', Tmp);
    end;

    if (Sounds.Style <> 'tones') or (Sounds.Volume <> 60) or not Sounds.OnReply
       or not Sounds.OnAsk or not Sounds.OnFailed or not Sounds.OnBackground then
    begin
      Tmp := TJsonObject.Create;
      if Sounds.Style <> 'tones' then Tmp.PutStr('style', Sounds.Style);
      if Sounds.Volume <> 60 then Tmp.PutInt('volume', Sounds.Volume);
      if not Sounds.OnReply then Tmp.PutBool('on_reply', False);
      if not Sounds.OnAsk then Tmp.PutBool('on_ask', False);
      if not Sounds.OnFailed then Tmp.PutBool('on_failed', False);
      if not Sounds.OnBackground then Tmp.PutBool('on_background', False);
      Root.PutObject('sounds', Tmp);
    end;

    if (STT.Engine <> '') or (STT.Model <> '') or (STT.Language <> '')
       or (STT.SherpaModel <> '') or (STT.Wyoming <> '') or (STT.GeminiModel <> '') then
    begin
      Tmp := TJsonObject.Create;
      if STT.Engine <> '' then Tmp.PutStr('engine', STT.Engine);
      if STT.Model <> '' then Tmp.PutStr('model', STT.Model);
      if STT.Language <> '' then Tmp.PutStr('language', STT.Language);
      if STT.SherpaModel <> '' then Tmp.PutStr('sherpa_model', STT.SherpaModel);
      if STT.Wyoming <> '' then Tmp.PutStr('wyoming', STT.Wyoming);
      if STT.GeminiModel <> '' then Tmp.PutStr('gemini_model', STT.GeminiModel);
      Root.PutObject('stt', Tmp);
    end;

    { Only emit prompt_cache when non-default -- keeps stock configs
      tidy. Default flipped to 1h in PR #314 (bench/swe/README.md): an
      operator setting TTL back to "5m" or any other non-default needs
      the value to round-trip; same for the explicit-off path. Reading
      back: missing object => defaults (enabled, 1h). }
    if (not PromptCache.Enabled) or ((PromptCache.TTL <> '') and (PromptCache.TTL <> '1h'))
       or PromptCache.Warm then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutBool('enabled', PromptCache.Enabled);
      Tmp.PutStr ('ttl',     PromptCache.TTL);
      if PromptCache.Warm then Tmp.PutBool('warm', True);
      Root.PutObject('prompt_cache', Tmp);
    end;

    { prompt_suggestions: only when a key is off its default, like
      prompt_cache; missing object => the defaults. }
    if (not PromptSuggestions.Enabled) or (PromptSuggestions.Context <> 'auto') or
       (PromptSuggestions.History <> 10) or
       (PromptSuggestions.MaxSessionTokens <> 50000) then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutBool('enabled',            PromptSuggestions.Enabled);
      Tmp.PutStr ('context',            PromptSuggestions.Context);
      Tmp.PutInt ('history',            PromptSuggestions.History);
      Tmp.PutInt ('max_session_tokens', PromptSuggestions.MaxSessionTokens);
      Root.PutObject('prompt_suggestions', Tmp);
    end;

    if Length(AllowSenders) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(AllowSenders) do Arr.AddStr(AllowSenders[i]);
      Root.PutArray('allow_senders', Arr);
    end;

    { vault_tools_enabled defaults OFF (PR #314) -- emit only the explicit-on
      so a fresh config stays tidy and an operator's Y round-trips. }
    if VaultToolsEnabled then
      Root.PutBool('vault_tools_enabled', True);
    { web_fetch_enabled defaults ON. Mirror the default-on fields: emit only
      the explicit-OFF so an operator who opted OUT round-trips (without this
      the off choice would silently revert to on next LoadConfig), and a
      fresh config stays tidy. }
    if not WebFetchEnabled then
      Root.PutBool('web_fetch_enabled', False);
    if FastModel <> '' then Root.PutStr('fast_model', FastModel);
    { cron_tool_enabled defaults OFF; emit only the explicit-on so an
      operator who opted into model-scheduled jobs round-trips. }
    if CronToolEnabled then
      Root.PutBool('cron_tool_enabled', True);
    if DesktopToolsEnabled then
      Root.PutBool('desktop_tools_enabled', True);
    if AgentToolsEnabled then
      Root.PutBool('agent_tools_enabled', True);
    { relay_wait_timeout_ms: 0 (the default) means "use the Pascal-
      side RelayDefaultWaitTimeoutMs"; only emit when the operator
      set a non-default value so future bumps to the constant flow
      through and a fresh config stays tidy. }
    if RelayWaitTimeoutMs > 0 then
      Root.PutInt('relay_wait_timeout_ms', RelayWaitTimeoutMs);
    if ContextWindow > 0 then
      Root.PutInt('context_window', ContextWindow);
    { RenderMarkdown defaults to True; emit only when operator
      explicitly disabled it so they can flip it back via config.json
      and we round-trip correctly. }
    if not RenderMarkdown then
      Root.PutBool('render_markdown', False);
    { Same round-trip rule as RenderMarkdown -- default is True, only
      emit on the explicit-off path so 'memory_search: false' sticks
      across SaveConfig + LoadConfig. }
    if not VectorSearchEnabled then
      Root.PutBool('vector_search_enabled', False);
    { Reranking: opt-in, so only emit when enabled / customised (keeps the
      default config.json unchanged for the common case). }
    if RerankSearchEnabled then
      Root.PutBool('rerank_search_enabled', True);
    if RerankModel <> '' then
      Root.PutStr('rerank_model', RerankModel);
    if (RerankBackend <> '') and (RerankBackend <> 'auto') then
      Root.PutStr('rerank_backend', RerankBackend);
    { Tool output cap: emit only when it differs from the default --
      including an explicit 0 (opt-OUT), which must round-trip or the
      next LoadConfig would silently re-enable the cap. }
    if ToolOutputCap <> DefaultToolOutputCap then
      Root.PutInt('tool_output_cap', ToolOutputCap);
    { stats_collection_enabled, checkpoints_enabled, orient_task_aware:
      defaults flipped to ON in PR #314 (the six free behavioral toggles
      from the bench's ablation). Emit only the explicit-off so an
      operator answering N to onboarding (or editing the field by hand)
      sees the choice round-trip. Without this, an opt-out silently
      reverts to the on-by-default behavior on the next load -- privacy
      / storage / behavior opt-outs do not stick. }
    if not StatsCollectionEnabled then
      Root.PutBool('stats_collection_enabled', False);
    if not CheckpointsEnabled then
      Root.PutBool('checkpoints_enabled', False);
    { Default ON -- emit only the explicit-off so an onboarding "N" (or a
      locked-down deploy disabling the /v1/workflows surface) round-trips. }
    if not WorkflowsEnabled then
      Root.PutBool('workflows_enabled', False);
    if WorkflowsAutoApprove then
      Root.PutBool('workflows_auto_approve', True);
    { Persist the PRE-expansion "database" section so an env secret marker
      round-trips as the placeholder, never the resolved value. Fall back to
      DatabaseJSON only when there is no raw section (e.g. a programmatically
      set config, which carries no env markers). }
    if Trim(DatabaseRawJSON) <> '' then
      Root.PutRaw('database', DatabaseRawJSON)
    else if Trim(DatabaseJSON) <> '' then
      Root.PutRaw('database', DatabaseJSON);
    { Default OFF -- emit only the explicit-on so an operator opt-in
      (onboarding or hand-edit) sticks across save/load. }
    if MemoryDistillEnabled then
      Root.PutBool('memory_distill_enabled', True);
    { Emit only when changed from the 2000 default (0 = injection off both
      round-trip). }
    if MemoryFactsBudget <> 2000 then
      Root.PutInt('memory_facts_budget', MemoryFactsBudget);
    { Same rule: emit when changed from the default, 0 included, so an
      operator who removed the cap keeps it removed. }
    if MemoryCoreBudgetBytes <> 16384 then
      Root.PutInt('memory_core_budget_bytes', MemoryCoreBudgetBytes);
    if BackgroundModel <> '' then
      Root.PutStr('background_model', BackgroundModel);
    if ShellTimeoutSec <> 600 then
      Root.PutInt('shell_timeout_sec', ShellTimeoutSec);
    { execute_code: only once the default language is not auto. }
    if (ExecuteCodeDefaultLang <> '') and (ExecuteCodeDefaultLang <> 'auto') then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutStr('default_lang', ExecuteCodeDefaultLang);
      Root.PutObject('execute_code', Tmp);
    end;
    if not MCPCodeModeDefault then
      Root.PutBool('mcp_codemode_default', False);
    if BackgroundJobsMax <> 6 then
      Root.PutInt('background_jobs_max', BackgroundJobsMax);
    if Length(Permissions) > 0 then
    begin
      Arr := TJsonArray.Parse(PermissionRulesToJSON(Permissions));
      Root.PutArray('permissions', Arr);
    end;
    if PermissionsAskTimeoutSec <> 300 then
      Root.PutInt('permissions_ask_timeout_sec', PermissionsAskTimeoutSec);
    if (PermissionsAskBefore <> abImportant) or PermissionsAskBeforeSet then
      Root.PutStr('permissions_ask_before', AskBeforeName(PermissionsAskBefore));
    if (not Worktree.Enabled) or (Worktree.Directory <> '') then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutBool('enabled', Worktree.Enabled);
        if Worktree.Directory <> '' then Tmp.PutStr('directory', Worktree.Directory);
        Root.PutObject('worktree', Tmp);
      finally
        Tmp.Free;   { nil after PutObject took ownership }
      end;
    end;
    if Cli.Attach <> 'off' then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutStr('attach', Cli.Attach);
        Root.PutObject('cli', Tmp);
      finally
        Tmp.Free;
      end;
    end;
    if Length(Instructions) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Instructions) do Arr.AddStr(Instructions[i]);
      Root.PutArray('instructions', Arr);
    end;
    if (Maintenance.KeepSupersededDays <> 30) or (Maintenance.UnusedSkillDays <> 30)
       or (Maintenance.ChatImagesDays <> 1) or Maintenance.Review or Maintenance.Backup or not Maintenance.Auto
       or (Maintenance.At <> DefaultMaintenanceAt) then
    begin
      Tmp := TJsonObject.Create;
      try
        if not Maintenance.Auto then
          Tmp.PutBool('auto', False);
        if Maintenance.At <> DefaultMaintenanceAt then
          Tmp.PutStr('at', Maintenance.At);
        Tmp.PutInt ('keep_superseded_days', Maintenance.KeepSupersededDays);
        Tmp.PutInt ('unused_skill_days',    Maintenance.UnusedSkillDays);
        if Maintenance.ChatImagesDays <> 1 then
          Tmp.PutInt('chat_images_days', Maintenance.ChatImagesDays);
        Tmp.PutBool('review',               Maintenance.Review);
        Tmp.PutBool('backup',               Maintenance.Backup);
        Root.PutObject('maintenance', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    if SessionsCleanupDays > 0 then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutInt('cleanup_days', SessionsCleanupDays);
        Root.PutObject('sessions', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    if (Backup.Dir <> '') or (Backup.KeepDaily <> 7) or (Backup.KeepWeekly <> 4)
       or (Backup.KeepMonthly <> 6) or (not Backup.IncludeSecrets) then
    begin
      Tmp := TJsonObject.Create;
      try
        if Backup.Dir <> '' then Tmp.PutStr('dir', Backup.Dir);
        Tmp.PutInt('keep_daily',   Backup.KeepDaily);
        Tmp.PutInt('keep_weekly',  Backup.KeepWeekly);
        Tmp.PutInt('keep_monthly', Backup.KeepMonthly);
        { Default on; emit only the explicit opt-out so it round-trips. }
        if not Backup.IncludeSecrets then Tmp.PutBool('include_secrets', False);
        Root.PutObject('backup', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    { CheckpointsKeepLast default flipped from 0 (=> use library
      default 32) to an explicit 32 in PR #314. Emit when it differs --
      0 and other values both round-trip. }
    if CheckpointsKeepLast <> 32 then
      Root.PutInt('checkpoints_keep_last', CheckpointsKeepLast);
    { Default True -- emit only the explicit-off so it round-trips
      (same rule as render_markdown / vector_search_enabled). }
    if not PromptwareEnabled then
      Root.PutBool('promptware_enabled', False);
    { Default False -- emit only the explicit-on so fresh configs stay
      tidy and an opt-in round-trips. }
    if OrientTaskAware then
      Root.PutBool('orient_task_aware', True);
    { condense_reversible: default flipped to OFF in PR #289. Emit
      only the explicit-on so fresh configs stay tidy. }
    if CondenseReversible then
      Root.PutBool('condense_reversible', True);
    { max_iterations_wrapup: on by default, so only the opt-out is written. }
    if not MaxIterationsWrapUp then
      Root.PutBool('max_iterations_wrapup', False);
    { repeat_read_skip and read_streak_nudge: only when not the default. }
    if not RepeatReadSkip then
      Root.PutBool('repeat_read_skip', False);
    if ReadStreakNudge <> 10 then
      Root.PutInt('read_streak_nudge', ReadStreakNudge);
    { max_iterations: 0 is "each surface's default" and is left out. }
    if MaxIterations > 0 then
      Root.PutInt('max_iterations', MaxIterations);
    { provider_timeout_seconds: the default (or 0, which means it) is left
      out; any other value is written as read, so a save keeps it. }
    if (ProviderTimeoutSec > 0) and
       (ProviderTimeoutSec <> DefaultProviderTimeoutSeconds) then
      Root.PutInt('provider_timeout_seconds', ProviderTimeoutSec);
    { hashline_enabled: default True. Emit only the explicit OFF so
      small-model operators who answer N to PromptHashline (or who
      set the field via config edit) see their choice round-trip;
      Y-keepers don't get a redundant "hashline_enabled": true in
      their config.json. CLI --no-hashline still works as a per-run
      override. }
    if not HashlineEnabled then
      Root.PutBool('hashline_enabled', False);
    if Heartbeat.Enabled
       or (Heartbeat.IntervalMins <> 30)
       or (Heartbeat.ContentPath <> '')
       or (Heartbeat.Channel <> '') then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutBool('enabled',       Heartbeat.Enabled);
        Tmp.PutInt ('interval_mins', Heartbeat.IntervalMins);
        if Heartbeat.ContentPath <> '' then
          Tmp.PutStr('content_path', Heartbeat.ContentPath);
        if Heartbeat.Channel <> '' then
          Tmp.PutStr('channel', Heartbeat.Channel);
        Root.PutObject('heartbeat', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    { shell_backend always round-trips. Emit the kind string and,
      when docker is selected, the docker subobject too -- writing
      it out always (even on local) would clutter every stock
      config; only emit when the operator picked docker OR diverged
      from defaults. }
    if ShellBackend = sbDocker then
      Root.PutStr('shell_backend', 'docker')
    else if ShellBackend = sbLocal then
      { Default; skip emission unless someone touched the docker
        subobject -- in which case we still emit "local" to keep
        the file self-explanatory about which backend is active. }
      if (ShellBackendDocker.Image <> DefaultDockerShellImage)
         or (ShellBackendDocker.Network <> 'bridge')
         or (ShellBackendDocker.User <> '')
         or ShellBackendDocker.Privileged then
        Root.PutStr('shell_backend', 'local');
    if (ShellBackend = sbDocker)
       or (ShellBackendDocker.Image <> DefaultDockerShellImage)
       or (ShellBackendDocker.Network <> 'bridge')
       or (ShellBackendDocker.User <> '')
       or ShellBackendDocker.Privileged then
    begin
      Tmp := TJsonObject.Create;
      try
        { Only an image that was chosen: a config that names none follows
          the default, also when a later release changes it. (Until
          2026-12-24 the default was written out here, so a config saved
          before then names debian:bookworm-slim and keeps it.) }
        if ShellBackendDocker.Image <> DefaultDockerShellImage then
          Tmp.PutStr('image',    ShellBackendDocker.Image);
        Tmp.PutStr('network',    ShellBackendDocker.Network);
        if ShellBackendDocker.User <> '' then Tmp.PutStr('user', ShellBackendDocker.User);
        if ShellBackendDocker.Privileged then Tmp.PutBool('privileged', True);
        Root.PutObject('shell_backend_docker', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    { auto_router.enabled default flipped to ON in PR #314: the opt-out
      (enabled false) is written, so it round-trips. Each field only when
      it differs from the default, as the flat keys: written whole, the
      file's "enabled": true won over a profile that turns the router
      off (config.json wins over a profile). }
    begin
      Tmp := TJsonObject.Create;
      try
        if not AutoRouter.Enabled then Tmp.PutBool('enabled', False);
        if AutoRouter.EasyProvider <> '' then Tmp.PutStr('easy_provider', AutoRouter.EasyProvider);
        if AutoRouter.EasyModel <> '' then Tmp.PutStr('easy_model', AutoRouter.EasyModel);
        if AutoRouter.EasyMaxTokens <> 500 then Tmp.PutInt('easy_max_tokens', AutoRouter.EasyMaxTokens);
        { Emit the structural-score weights only when the operator has
          diverged from the defaults -- keeps fresh configs uncluttered while
          preserving any hand-tuning across a round-trip. }
        if not SameRouterWeights(AutoRouter.Weights, DefaultAutoRouterWeights) then
        begin
          WTmp := TJsonObject.Create;
          try
            WTmp.PutFloat('tokens',         AutoRouter.Weights.Tokens);
            WTmp.PutFloat('code_fence',     AutoRouter.Weights.CodeFence);
            WTmp.PutFloat('list_item',      AutoRouter.Weights.ListItem);
            WTmp.PutFloat('heading',        AutoRouter.Weights.Heading);
            WTmp.PutFloat('hard_keyword',   AutoRouter.Weights.HardKeyword);
            WTmp.PutFloat('easy_keyword',   AutoRouter.Weights.EasyKeyword);
            WTmp.PutFloat('write_run_tool', AutoRouter.Weights.WriteRunTool);
            WTmp.PutFloat('bias',           AutoRouter.Weights.Bias);
            WTmp.PutFloat('threshold',      AutoRouter.Weights.Threshold);
            Tmp.PutObject('weights', WTmp);
          except
            WTmp.Free; raise;
          end;
        end;
        if JsonHasKeys(Tmp) then Root.PutObject('auto_router', Tmp)
        else FreeAndNil(Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    { Self-improving skills -- emit when ANYTHING differs from the new
      defaults so the round-trip is honest. Distiller.Enabled default
      flipped to True in PR #314, so the gate ALSO has to fire on the
      explicit-off path (without `not Distiller.Enabled` here, an
      onboarding-skip + manual distiller=false flip would silently
      revert to on). SelfManage / ProgressiveDisclosure / AutoApprove
      defaults stay False -- gate emits when any is True. }
    if SelfImprovingSkills.SelfManage
       or SelfImprovingSkills.ProgressiveDisclosure
       or SelfImprovingSkills.AutoApprove
       or (not SelfImprovingSkills.Distiller.Enabled)
       or (Length(SelfImprovingSkills.GuardDeny) > 0)
       or (SelfImprovingSkills.Distiller.MinToolCalls <> 5)
       or (SelfImprovingSkills.Distiller.Model <> '') then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutBool('self_manage',            SelfImprovingSkills.SelfManage);
        Tmp.PutBool('progressive_disclosure', SelfImprovingSkills.ProgressiveDisclosure);
        Tmp.PutBool('auto_approve',           SelfImprovingSkills.AutoApprove);
        Arr := TJsonArray.Create;
        for i := 0 to High(SelfImprovingSkills.GuardDeny) do
          Arr.AddStr(SelfImprovingSkills.GuardDeny[i]);
        Tmp.PutArray('guard_deny', Arr);
        Tmp2 := TJsonObject.Create;
        try
          Tmp2.PutBool('enabled',        SelfImprovingSkills.Distiller.Enabled);
          Tmp2.PutInt ('min_tool_calls', SelfImprovingSkills.Distiller.MinToolCalls);
          Tmp2.PutStr ('model',          SelfImprovingSkills.Distiller.Model);
          Tmp.PutObject('distiller', Tmp2);
        except
          Tmp2.Free; raise;
        end;
        Root.PutObject('self_improving_skills', Tmp);
      except
        Tmp.Free; raise;
      end;
    end;
    if AnthropicServerTools.WebSearch
       or AnthropicServerTools.WebFetch
       or (AnthropicServerTools.WebSearchMaxUses > 0)
       or (AnthropicServerTools.WebFetchMaxUses > 0) then
    begin
      Tmp := TJsonObject.Create;
      if AnthropicServerTools.WebSearch then Tmp.PutBool('web_search', True);
      if AnthropicServerTools.WebSearchMaxUses > 0 then
        Tmp.PutInt('web_search_max_uses', AnthropicServerTools.WebSearchMaxUses);
      if AnthropicServerTools.WebFetch then Tmp.PutBool('web_fetch', True);
      if AnthropicServerTools.WebFetchMaxUses > 0 then
        Tmp.PutInt('web_fetch_max_uses', AnthropicServerTools.WebFetchMaxUses);
      Root.PutObject('anthropic_server_tools', Tmp);
    end;
    { Always emit -- the default flipped to True in #146, so an
      operator who sets web_search: false in config.json needs that
      setting to round-trip. Skipping the emit when False would let
      the default win on the next load. }
    Tmp := TJsonObject.Create;
    Tmp.PutBool('web_search', OpenAIServerTools.WebSearch);
    Root.PutObject('openai_server_tools', Tmp);

    { Same round-trip rule as the OpenAI block: the default is True,
      so we must emit unconditionally -- otherwise `google_search:
      false` in config.json silently reverts on the next load. }
    Tmp := TJsonObject.Create;
    Tmp.PutBool('google_search', GeminiServerTools.GoogleSearch);
    Root.PutObject('gemini_server_tools', Tmp);

    { advisor: provider and model always, so the web UI's Settings form --
      which renders exactly the keys GET /v1/config returns -- has the two
      fields an operator must fill in to turn it on. The two limits only
      once changed, so a stock config does not pin today's defaults. }
    Tmp := TJsonObject.Create;
    Tmp.PutStr('provider', Advisor.Provider);
    Tmp.PutStr('model',    Advisor.Model);
    if Advisor.MaxCallsPerTurn <> AdvisorDefaultMaxCallsPerTurn then
      Tmp.PutInt('max_calls_per_turn', Advisor.MaxCallsPerTurn);
    if Advisor.MaxContextChars <> AdvisorDefaultMaxContextChars then
      Tmp.PutInt('max_context_chars', Advisor.MaxContextChars);
    Root.PutObject('advisor', Tmp);

    { Emit stream_reliability only when at least one knob differs
      from the defaults -- keeps stock configs tidy. The reader
      below initialises each field from the live default before
      overlaying JSON values so missing keys round-trip cleanly. }
    if (StreamReliability.EmptyRetryAttempts    <> 2)         or
       (StreamReliability.EmptyRetryBackoffMs   <> 750)       or
       (StreamReliability.StreamIdleTimeoutMs   <> 150 * 1000) or
       (not StreamReliability.ToolCallRepairEnabled)          then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutInt ('empty_retry_attempts',     StreamReliability.EmptyRetryAttempts);
      Tmp.PutInt ('empty_retry_backoff_ms',   StreamReliability.EmptyRetryBackoffMs);
      Tmp.PutInt ('stream_idle_timeout_ms',   StreamReliability.StreamIdleTimeoutMs);
      Tmp.PutBool('tool_call_repair_enabled', StreamReliability.ToolCallRepairEnabled);
      Root.PutObject('stream_reliability', Tmp);
    end;

    Arr := TJsonArray.Create;
    for i := 0 to High(Providers) do
    begin
      Tmp := ProviderToJSON(Providers[i]);
      Arr.AddObject(Tmp);
    end;
    Root.PutArray('providers', Arr);

    Arr := TJsonArray.Create;
    for i := 0 to High(MCPServers) do
    begin
      Tmp := MCPToJSON(MCPServers[i], MCPCodeModeDefault);
      Arr.AddObject(Tmp);
    end;
    Root.PutArray('mcp_servers', Arr);

    { mcp_progressive_disclosure: default True (since the Replicate MCP
      / GitHub MCP / fat-catalog-by-default reality). Emit only the
      explicit OFF so operators who flipped it off via onboarding see
      their choice round-trip; on-keepers don't get a redundant
      "mcp_progressive_disclosure": true in their config.json. }
    if not MCPProgressiveDisclosure then
      Root.PutBool('mcp_progressive_disclosure', False);
    { Same emit-only-when-off shape (and the same trap the flag round-trip
      test exists for): loading an opt-out without writing it back means the
      next SaveConfig silently re-enables it. }
    if not BuiltinProgressiveDisclosure then
      Root.PutBool('builtin_progressive_disclosure', False);

    { mcp_compact_results: same shape, same reason. Loading it without
      writing it back meant any command that calls SaveConfig regenerated
      the file WITHOUT the key, so the next load restored the default True
      and quietly re-enabled result rewriting against the operator's
      explicit choice. Emit only the OFF, so on-keepers keep a clean file. }
    if not MCPCompactResults then
      Root.PutBool('mcp_compact_results', False);
    if MCPOAuthClientMetadataURL <> '' then
      Root.PutStr('mcp_oauth_client_metadata_url', MCPOAuthClientMetadataURL);

    { compaction: same emit-only-when-changed shape. A block of five
      defaults in every config.json would read as five decisions the
      operator never made; writing it only when something differs
      keeps the file to what was actually chosen -- while still
      round-tripping every override through SaveConfig. }
    if PlanModel <> '' then Root.PutStr('plan_model', PlanModel);
    { only once it is not the default, so a config that never set it is
      written as it was }
    if Thinking <> '' then Root.PutStr('thinking', ThinkingLevelName(Thinking));

    { prune: emitted only when touched, same reason as compaction -- a
      block of defaults reads as decisions nobody made. }
    if Prune.Enabled or
       (Prune.ThresholdTokens    <> 60000) or
       (Prune.ProtectTailTokens  <> 20000) or
       (Prune.MinCandidateTokens <> 400) or
       (Prune.PreviewChars       <> 400) or
       (Prune.MinIterations      <> 8) then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutBool('enabled',              Prune.Enabled);
      Tmp.PutInt ('threshold_tokens',     Prune.ThresholdTokens);
      Tmp.PutInt ('protect_tail_tokens',  Prune.ProtectTailTokens);
      Tmp.PutInt ('min_candidate_tokens', Prune.MinCandidateTokens);
      Tmp.PutInt ('preview_chars',        Prune.PreviewChars);
      Tmp.PutInt ('min_iterations',       Prune.MinIterations);
      Root.PutObject('prune', Tmp);
    end;

    if (not Compaction.Enabled) or
       (Compaction.ThresholdTokens    <> 0) or
       (Compaction.RetainBudgetTokens <> 20000) or
       (Compaction.KeepRecentTurns    <> 8) or
       (Compaction.SummaryBudget      <> 800) then
    begin
      Tmp := TJsonObject.Create;
      Tmp.PutBool('enabled',              Compaction.Enabled);
      Tmp.PutInt ('threshold_tokens',     Compaction.ThresholdTokens);
      Tmp.PutInt ('retain_budget_tokens', Compaction.RetainBudgetTokens);
      Tmp.PutInt ('recent_turns',         Compaction.KeepRecentTurns);
      Tmp.PutInt ('summary_budget',       Compaction.SummaryBudget);
      Root.PutObject('compaction', Tmp);
    end;

    if (DecisionsChannel <> '') or (Length(DecisionsAnswerFrom) > 0) then
    begin
      Tmp := TJsonObject.Create;
      try
        if DecisionsChannel <> '' then Tmp.PutStr('channel', DecisionsChannel);
        if Length(DecisionsAnswerFrom) > 0 then
        begin
          Arr := TJsonArray.Create;
          for i := 0 to High(DecisionsAnswerFrom) do Arr.AddStr(DecisionsAnswerFrom[i]);
          Tmp.PutArray('answer_from', Arr);
        end;
        Root.PutObject('decisions', Tmp);
      finally
        Tmp.Free;
      end;
    end;

    if TeamsClaimLeaseMinutes <> 120 then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutInt('claim_lease_minutes', TeamsClaimLeaseMinutes);
        Root.PutObject('teams', Tmp);
      finally
        Tmp.Free;
      end;
    end;

    if (Verification.ScenariosDir <> '') or (Verification.MaxRounds <> 2) then
    begin
      Tmp := TJsonObject.Create;
      try
        Tmp.PutStr('scenarios', Verification.ScenariosDir);
        Tmp.PutInt('max_rounds', Verification.MaxRounds);
        Root.PutObject('verification', Tmp);
      finally
        Tmp.Free;
      end;
    end;

    { guide: only what differs from the default, so a profile's guide
      still applies over a saved file }
    if Trim(GuideRawJSON) <> '' then
      Root.PutRaw('guide', GuideRawJSON)
    else if (ProfileName = '') and (GuideConfigToJSON(Guide) <> '') then
      Root.PutRaw('guide', GuideConfigToJSON(Guide));

    if (Length(DecisionModels.Backends) > 0) or (Length(DecisionModels.Points) > 0)
       or not DecisionModels.RequireBench then
    begin
      Tmp := TJsonObject.Create;
      try
        DecArr := TJsonArray.Create;
        for i := 0 to High(DecisionModels.Backends) do
        begin
          DecItem := TJsonObject.Create;
          DecItem.PutStr('name', DecisionModels.Backends[i].Name);
          DecItem.PutStr('kind', DecisionModels.Backends[i].Kind);
          if DecisionModels.Backends[i].Provider <> '' then
            DecItem.PutStr('provider', DecisionModels.Backends[i].Provider);
          if DecisionModels.Backends[i].APIBase <> '' then
            DecItem.PutStr('api_base', DecisionModels.Backends[i].APIBase);
          if DecisionModels.Backends[i].APIKey <> '' then
            DecItem.PutStr('api_key', DecisionModels.Backends[i].APIKey);
          if DecisionModels.Backends[i].Model <> '' then
            DecItem.PutStr('model', DecisionModels.Backends[i].Model);
          DecArr.AddObject(DecItem);
        end;
        Tmp.PutArray('backends', DecArr);
        DecItem := TJsonObject.Create;
        for i := 0 to High(DecisionModels.Points) do
          DecItem.PutStr(DecisionModels.Points[i].Point, DecisionModels.Points[i].Backend);
        Tmp.PutObject('points', DecItem);
        if not DecisionModels.RequireBench then
          Tmp.PutBool('require_bench', False);
        Root.PutObject('decision_models', Tmp);
      finally
        Tmp.Free;
      end;
    end;

    Arr := TJsonArray.Create;
    for i := 0 to High(Crons) do
    begin
      Tmp := CronToJSON(Crons[i]);
      Arr.AddObject(Tmp);
    end;
    Root.PutArray('crons', Arr);

    if Length(Channels) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Channels) do
      begin
        Tmp := TJsonObject.Create;
        Tmp.PutStr('name',   Channels[i].Name);
        Tmp.PutStr('kind',   Channels[i].Kind);
        Tmp.PutStr('target', Channels[i].Target);
        Arr.AddObject(Tmp);
      end;
      Root.PutArray('channels', Arr);
    end;

    Arr := TJsonArray.Create;
    for i := 0 to High(Skills) do
    begin
      Tmp := SkillToJSON(Skills[i]);
      Arr.AddObject(Tmp);
    end;
    Root.PutArray('skills', Arr);

    if Length(Subagents) > 0 then
    begin
      Arr := TJsonArray.Create;
      for i := 0 to High(Subagents) do
      begin
        Tmp := SubagentToJSON(Subagents[i]);
        Arr.AddObject(Tmp);
      end;
      Root.PutArray('subagents', Arr);
    end;
    { Emit only on the non-default (opt-out) path so default installs stay tidy
      -- absence parses back to the True default. }
    if not SubagentsEnabled then
      Root.PutBool('subagents_enabled', False);

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

(* decision_models: { backends: [{name, kind, provider, api_base, api_key, model}],
                      points: {"<point>": "<backend name>"}, require_bench } *)
procedure LoadDecisionModelsConfig(Obj: TJsonObject; var D: TDecisionModelsConfig);
var
  Arr: TJsonArray;
  It, Pts: TJsonObject;
  Keys: TStringList;
  i: Integer;
  B: TDecisionModelBackendConfig;
begin
  D.RequireBench := Obj.GetBool('require_bench', D.RequireBench);
  Arr := Obj.ChildArray('backends');
  if Arr <> nil then
  try
    SetLength(D.Backends, 0);
    for i := 0 to Arr.Count - 1 do
    begin
      It := Arr.ItemObject(i);
      if It = nil then Continue;
      try
        B := Default(TDecisionModelBackendConfig);
        B.Name     := Trim(It.GetStr('name', ''));
        B.Kind     := LowerCase(Trim(It.GetStr('kind', '')));
        B.Provider := Trim(It.GetStr('provider', ''));
        B.APIBase  := Trim(It.GetStr('api_base', ''));
        B.APIKey   := Trim(It.GetStr('api_key', ''));
        B.Model    := Trim(It.GetStr('model', ''));
        if B.Name = '' then Continue;
        SetLength(D.Backends, Length(D.Backends) + 1);
        D.Backends[High(D.Backends)] := B;
      finally
        It.Free;
      end;
    end;
  finally
    Arr.Free;
  end;
  Pts := Obj.ChildObject('points');
  if Pts <> nil then
  try
    SetLength(D.Points, 0);
    Keys := Pts.Keys;
    try
      for i := 0 to Keys.Count - 1 do
        if Trim(Pts.GetStr(Keys[i], '')) <> '' then
        begin
          SetLength(D.Points, Length(D.Points) + 1);
          D.Points[High(D.Points)].Point   := LowerCase(Trim(Keys[i]));
          D.Points[High(D.Points)].Backend := Trim(Pts.GetStr(Keys[i], ''));
        end;
    finally
      Keys.Free;
    end;
  finally
    Pts.Free;
  end;
end;

procedure TConfig.FromJSON(const S: string);
var
  Root, Obj, Item, Sub, SubHdrs: TJsonObject;
  Arr, ToolsArr: TJsonArray;
  HdrKeys: TStringList;
  i, j: Integer;
  AskLevel: TAskBeforeLevel;
  GuideWarn: TStringList;
  GuideWarnIdx: Integer;
begin
  if Trim(S) = '' then Exit;
  Root := TJsonObject.Parse(S);
  if Root = nil then Exit;
  try
    DefaultProvider := Root.GetStr('default_provider', DefaultProvider);
    DefaultModel    := Root.GetStr('default_model',    DefaultModel);
    Profile         := Root.GetStr('profile',          Profile);   { PR #291 }
    Obj := Root.ChildObject('onboarding');
    if Obj <> nil then
    try
      OnboardedAt := Obj.GetStr('done_at', OnboardedAt);
      OnboardedBy := Obj.GetStr('by',      OnboardedBy);
    finally
      Obj.Free;
    end;
    if Root.Has('fallbacks') then
    begin
      Arr := Root.ChildArray('fallbacks');
      if Arr <> nil then
      try
        SetLength(Fallbacks, Arr.Count);
        for i := 0 to Arr.Count - 1 do
          Fallbacks[i] := Arr.ItemStr(i);
      finally
        Arr.Free;
      end;
      { FromJSON is merge-style (LoadConfig layers profile JSON, then
        config.json). A later layer that overrides "fallbacks" but omits
        "fallback_models" must NOT keep an inherited model array -- it would be
        index-paired with the NEW providers and apply one provider's model to
        another. Clear it here; the block below repopulates if this layer
        actually carries fallback_models. }
      if not Root.Has('fallback_models') then
        SetLength(FallbackModels, 0);
    end;
    if Root.Has('fallback_models') then
    begin
      Arr := Root.ChildArray('fallback_models');
      if Arr <> nil then
      try
        SetLength(FallbackModels, Arr.Count);
        for i := 0 to Arr.Count - 1 do
          FallbackModels[i] := Arr.ItemStr(i);
      finally
        Arr.Free;
      end;
    end;

    Obj := Root.ChildObject('gateway');
    if Obj <> nil then
    try
      Gateway.LogLevel := Obj.GetStr('log_level', Gateway.LogLevel);
      Gateway.BindAddr := Obj.GetStr('bind_addr', Gateway.BindAddr);
      Gateway.Port     := Obj.GetInt('port',      Gateway.Port);
      Gateway.Token    := Obj.GetStr('token',     Gateway.Token);
      Gateway.MCPAskAgent := Obj.GetBool('mcp_ask_agent', Gateway.MCPAskAgent);
      Gateway.MaxImageBytes := Obj.GetInt('max_image_bytes', Gateway.MaxImageBytes);
      Gateway.MaxImages     := Integer(Obj.GetInt('max_images', Gateway.MaxImages));
      Arr := Obj.ChildArray('allowed_hosts');
      if Arr <> nil then
      try
        SetLength(Gateway.AllowedHosts, Arr.Count);
        for i := 0 to Arr.Count - 1 do
          Gateway.AllowedHosts[i] := Trim(Arr.ItemStr(i));
      finally
        Arr.Free;
      end;
    finally
      Obj.Free;
    end;

    { diagnostics.otel.* -- mirrors openclaw v2026.2+ keys so a
      config block ports cleanly. The env vars
      OTEL_EXPORTER_OTLP_ENDPOINT / OTEL_EXPORTER_OTLP_HEADERS take
      effect later in PasClaw.Otel.InitOtelFromConfig; we don't
      mutate the parsed values here so the round-trip toString stays
      faithful to what's in config.json. }
    Obj := Root.ChildObject('diagnostics');
    if Obj <> nil then
    try
      Sub := Obj.ChildObject('otel');
      if Sub <> nil then
      try
        Diagnostics.Otel.Enabled     := Sub.GetBool('enabled',     Diagnostics.Otel.Enabled);
        Diagnostics.Otel.Endpoint    := Sub.GetStr ('endpoint',    Diagnostics.Otel.Endpoint);
        Diagnostics.Otel.Protocol    := Sub.GetStr ('protocol',    Diagnostics.Otel.Protocol);
        Diagnostics.Otel.ServiceName := Sub.GetStr ('serviceName', Diagnostics.Otel.ServiceName);
        Diagnostics.Otel.SampleRate  := Sub.GetFloat('sampleRate', Diagnostics.Otel.SampleRate);
        Diagnostics.Otel.Traces      := Sub.GetBool('traces',      Diagnostics.Otel.Traces);
        Diagnostics.Otel.Metrics     := Sub.GetBool('metrics',     Diagnostics.Otel.Metrics);
        Diagnostics.Otel.Logs        := Sub.GetBool('logs',        Diagnostics.Otel.Logs);
        SubHdrs := Sub.ChildObject('headers');
        if SubHdrs <> nil then
        try
          HdrKeys := SubHdrs.Keys;
          try
            SetLength(Diagnostics.Otel.Headers, HdrKeys.Count);
            for i := 0 to HdrKeys.Count - 1 do
            begin
              Diagnostics.Otel.Headers[i].Name  := HdrKeys[i];
              Diagnostics.Otel.Headers[i].Value := SubHdrs.GetStr(HdrKeys[i], '');
            end;
          finally
            HdrKeys.Free;
          end;
        finally
          SubHdrs.Free;
        end;
      finally
        Sub.Free;
      end;
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('sandbox');
    if Obj <> nil then
    try
      Sandbox.RestrictToWorkspace       := Obj.GetBool('restrict_to_workspace',        Sandbox.RestrictToWorkspace);
      Sandbox.AllowReadOutsideWorkspace := Obj.GetBool('allow_read_outside_workspace', Sandbox.AllowReadOutsideWorkspace);
      Sandbox.Workspace                 := Obj.GetStr ('workspace',                    Sandbox.Workspace);
      Sandbox.ShellDenyEnabled          := Obj.GetBool('shell_deny_enabled',           Sandbox.ShellDenyEnabled);
      Sandbox.BlockPrivateNetworks      := Obj.GetBool('block_private_networks',       Sandbox.BlockPrivateNetworks);
      Arr := Obj.ChildArray('allow_read_paths');
      if Arr <> nil then
      try
        SetLength(Sandbox.AllowReadPaths, Arr.Count);
        for i := 0 to Arr.Count - 1 do Sandbox.AllowReadPaths[i] := Arr.ItemStr(i, '');
      finally
        Arr.Free;
      end;
      Arr := Obj.ChildArray('allow_write_paths');
      if Arr <> nil then
      try
        SetLength(Sandbox.AllowWritePaths, Arr.Count);
        for i := 0 to Arr.Count - 1 do Sandbox.AllowWritePaths[i] := Arr.ItemStr(i, '');
      finally
        Arr.Free;
      end;
      Arr := Obj.ChildArray('custom_shell_deny');
      if Arr <> nil then
      try
        SetLength(Sandbox.CustomShellDeny, Arr.Count);
        for i := 0 to Arr.Count - 1 do Sandbox.CustomShellDeny[i] := Arr.ItemStr(i, '');
      finally
        Arr.Free;
      end;
      Arr := Obj.ChildArray('protected_paths');
      if Arr <> nil then
      try
        SetLength(Sandbox.ProtectedPaths, Arr.Count);
        for i := 0 to Arr.Count - 1 do Sandbox.ProtectedPaths[i] := Arr.ItemStr(i, '');
      finally
        Arr.Free;
      end;
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('web_search');
    if Obj <> nil then
    try
      WebSearch.Provider   := Obj.GetStr('provider',    WebSearch.Provider);
      WebSearch.APIKey     := Obj.GetStr('api_key',     WebSearch.APIKey);
      WebSearch.BaseURL    := Obj.GetStr('base_url',    WebSearch.BaseURL);
      WebSearch.MaxResults := Obj.GetInt('max_results', WebSearch.MaxResults);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('computer_use');
    if Obj <> nil then
    try
      ComputerUse.Enabled      := Obj.GetBool('enabled',        ComputerUse.Enabled);
      ComputerUse.Control      := Obj.GetBool('control',        ComputerUse.Control);
      ComputerUse.QuietMs      := Integer(Obj.GetInt('quiet_ms', ComputerUse.QuietMs));
      ComputerUse.MaxImageEdge := Integer(Obj.GetInt('max_image_edge', ComputerUse.MaxImageEdge));
      ComputerUse.AttachImages := Obj.GetBool('attach_images',  ComputerUse.AttachImages);
      if ComputerUse.QuietMs < 0 then ComputerUse.QuietMs := 0;
      if ComputerUse.QuietMs > 60000 then ComputerUse.QuietMs := 60000;
      if ComputerUse.MaxImageEdge < 0 then ComputerUse.MaxImageEdge := 0;
      ComputerUse.TakeoverPx := Integer(Obj.GetInt('takeover_px', ComputerUse.TakeoverPx));
      if ComputerUse.TakeoverPx < 0 then ComputerUse.TakeoverPx := 0;
      if ComputerUse.TakeoverPx > 200 then ComputerUse.TakeoverPx := 200;
      ComputerUse.KeepImages := Integer(Obj.GetInt('keep_images', ComputerUse.KeepImages));
      if ComputerUse.KeepImages < 1 then ComputerUse.KeepImages := 1;
      if ComputerUse.KeepImages > 8 then ComputerUse.KeepImages := 8;
      ComputerUse.Takeover   := Obj.GetBool('takeover',    ComputerUse.Takeover);
      ComputerUse.Pointer    := Obj.GetBool('pointer',     ComputerUse.Pointer);
      ComputerUse.CornerStop := Obj.GetBool('corner_stop', ComputerUse.CornerStop);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('stt');
    if Obj <> nil then
    try
      STT.Engine   := Obj.GetStr('engine',   STT.Engine);
      STT.Model    := Obj.GetStr('model',    STT.Model);
      STT.Language := Obj.GetStr('language', STT.Language);
      STT.SherpaModel := Obj.GetStr('sherpa_model', STT.SherpaModel);
      STT.Wyoming  := Obj.GetStr('wyoming',  STT.Wyoming);
      STT.GeminiModel := Obj.GetStr('gemini_model', STT.GeminiModel);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('sounds');
    if Obj <> nil then
    try
      { the older name for 'droid' loads as it (PasClaw.Sounds) }
      Sounds.Style        := SoundStyleCanonical(Obj.GetStr('style', Sounds.Style));
      Sounds.Volume       := Integer(Obj.GetInt('volume', Sounds.Volume));
      if Sounds.Volume < 0 then Sounds.Volume := 0;
      if Sounds.Volume > 100 then Sounds.Volume := 100;
      Sounds.OnReply      := Obj.GetBool('on_reply',      Sounds.OnReply);
      Sounds.OnAsk        := Obj.GetBool('on_ask',        Sounds.OnAsk);
      Sounds.OnFailed     := Obj.GetBool('on_failed',     Sounds.OnFailed);
      Sounds.OnBackground := Obj.GetBool('on_background', Sounds.OnBackground);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('tts');
    if Obj <> nil then
    try
      TTS.Engine           := Obj.GetStr('engine',             TTS.Engine);
      TTS.Voice            := Obj.GetStr('voice',              TTS.Voice);
      TTS.ReplicateAPIKey  := Obj.GetStr('replicate_api_key',  TTS.ReplicateAPIKey);
      TTS.ReplicateBaseURL := Obj.GetStr('replicate_base_url', TTS.ReplicateBaseURL);
      TTS.WindowsVoice     := Obj.GetStr('windows_voice',      TTS.WindowsVoice);
      TTS.SherpaVoice      := Obj.GetStr('sherpa_voice',       TTS.SherpaVoice);
      TTS.DarianVoice      := Obj.GetStr('darian_voice',       TTS.DarianVoice);
      TTS.Wyoming          := Obj.GetStr('wyoming',            TTS.Wyoming);
      TTS.WyomingVoice     := Obj.GetStr('wyoming_voice',      TTS.WyomingVoice);
      TTS.ReplicateModel   := Obj.GetStr('replicate_model',    TTS.ReplicateModel);
      TTS.ReplicateVia     := LowerCase(Trim(Obj.GetStr('replicate_via', TTS.ReplicateVia)));
      TTS.GeminiModel      := Obj.GetStr('gemini_model',       TTS.GeminiModel);
      TTS.GeminiVoice      := Obj.GetStr('gemini_voice',       TTS.GeminiVoice);
      TTS.Live             := Obj.GetStr('live',               TTS.Live);
      TTS.LiveModel        := Obj.GetStr('live_model',         TTS.LiveModel);
      TTS.OpenAIBaseURL    := Obj.GetStr('openai_base_url',    TTS.OpenAIBaseURL);
      TTS.OpenAIAPIKey     := Obj.GetStr('openai_api_key',     TTS.OpenAIAPIKey);
      TTS.OpenAIModel      := Obj.GetStr('openai_model',       TTS.OpenAIModel);
      TTS.OpenAIVoice      := Obj.GetStr('openai_voice',       TTS.OpenAIVoice);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('prompt_cache');
    if Obj <> nil then
    try
      PromptCache.Enabled := Obj.GetBool('enabled', PromptCache.Enabled);
      PromptCache.TTL     := Obj.GetStr ('ttl',     PromptCache.TTL);
      PromptCache.Warm    := Obj.GetBool('warm',    PromptCache.Warm);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('prompt_suggestions');
    if Obj <> nil then
    try
      PromptSuggestions.Enabled := Obj.GetBool('enabled', PromptSuggestions.Enabled);
      PromptSuggestions.Context := LowerCase(Trim(Obj.GetStr('context',
                                     PromptSuggestions.Context)));
      { an unknown value is "auto", not an error at start-up }
      if (PromptSuggestions.Context <> 'recent') and
         (PromptSuggestions.Context <> 'session') then
        PromptSuggestions.Context := 'auto';
      PromptSuggestions.History := Integer(Obj.GetInt('history', PromptSuggestions.History));
      if PromptSuggestions.History < 0 then PromptSuggestions.History := 0;
      if PromptSuggestions.History > 50 then PromptSuggestions.History := 50;
      PromptSuggestions.MaxSessionTokens := Integer(Obj.GetInt('max_session_tokens',
                                              PromptSuggestions.MaxSessionTokens));
      if PromptSuggestions.MaxSessionTokens < 0 then PromptSuggestions.MaxSessionTokens := 0;
    finally
      Obj.Free;
    end;

    Arr := Root.ChildArray('allow_senders');
    if Arr <> nil then
    try
      SetLength(AllowSenders, Arr.Count);
      for i := 0 to Arr.Count - 1 do AllowSenders[i] := Arr.ItemStr(i, '');
    finally
      Arr.Free;
    end;

    VaultToolsEnabled   := Root.GetBool('vault_tools_enabled',   VaultToolsEnabled);
    WebFetchEnabled     := Root.GetBool('web_fetch_enabled',     WebFetchEnabled);
    ProviderRetryAttempts  := Integer(Root.GetInt('provider_retry_attempts',   ProviderRetryAttempts));
    ProviderRetryBackoffMs := Integer(Root.GetInt('provider_retry_backoff_ms', ProviderRetryBackoffMs));
    ProviderRetryMaxWaitMs := Integer(Root.GetInt('provider_retry_max_wait_ms', ProviderRetryMaxWaitMs));
    ProviderTimeoutSec := Integer(Root.GetInt('provider_timeout_seconds', ProviderTimeoutSec));
    MaxIterationsWrapUp    := Root.GetBool('max_iterations_wrapup', MaxIterationsWrapUp);
    RepeatReadSkip         := Root.GetBool('repeat_read_skip', RepeatReadSkip);
    ReadStreakNudge        := Root.GetInt('read_streak_nudge', ReadStreakNudge);
    if ReadStreakNudge < 0 then ReadStreakNudge := 0;
    MaxIterations          := Integer(Root.GetInt('max_iterations', MaxIterations));
    if MaxIterations < 0 then MaxIterations := 0;
    if MaxIterations > MaxIterationsCeiling then MaxIterations := MaxIterationsCeiling;
    CronToolEnabled     := Root.GetBool('cron_tool_enabled',     CronToolEnabled);
    FastModel           := Root.GetStr ('fast_model',            FastModel);
    DesktopToolsEnabled := Root.GetBool('desktop_tools_enabled', DesktopToolsEnabled);
    AgentToolsEnabled   := Root.GetBool('agent_tools_enabled',   AgentToolsEnabled);
    RelayWaitTimeoutMs  := Integer(Root.GetInt('relay_wait_timeout_ms',
                                                RelayWaitTimeoutMs));
    ContextWindow       := Integer(Root.GetInt('context_window', ContextWindow));
    if ContextWindow < 0 then ContextWindow := 0;
    MCPProgressiveDisclosure := Root.GetBool('mcp_progressive_disclosure',
                                              MCPProgressiveDisclosure);
    BuiltinProgressiveDisclosure := Root.GetBool('builtin_progressive_disclosure',
                                                  BuiltinProgressiveDisclosure);
    MCPCompactResults := Root.GetBool('mcp_compact_results',
                                      MCPCompactResults);
    MCPOAuthClientMetadataURL := Root.GetStr('mcp_oauth_client_metadata_url',
                                             MCPOAuthClientMetadataURL);
    PlanModel := Root.GetStr('plan_model', PlanModel);
    if Root.Has('thinking') then
    begin
      if IsThinkingLevelName(Root.GetStr('thinking', '')) then
        Thinking := NormalizeThinkingLevel(Root.GetStr('thinking', ''))
      else
        LogWarn('config: thinking "%s" is not default, off, low, medium or high -- keeping "%s"',
                [Root.GetStr('thinking', ''), ThinkingLevelName(Thinking)]);
    end;
    Obj := Root.ChildObject('prune');
    if Obj <> nil then
    try
      Prune.Enabled            := Obj.GetBool('enabled',              Prune.Enabled);
      Prune.ThresholdTokens    := Integer(Obj.GetInt('threshold_tokens',      Prune.ThresholdTokens));
      Prune.ProtectTailTokens  := Integer(Obj.GetInt('protect_tail_tokens',   Prune.ProtectTailTokens));
      Prune.MinCandidateTokens := Integer(Obj.GetInt('min_candidate_tokens',  Prune.MinCandidateTokens));
      Prune.PreviewChars       := Integer(Obj.GetInt('preview_chars',         Prune.PreviewChars));
      Prune.MinIterations      := Integer(Obj.GetInt('min_iterations',        Prune.MinIterations));
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('compaction');
    if Obj <> nil then
    try
      Compaction.Enabled            := Obj.GetBool('enabled',              Compaction.Enabled);
      Compaction.ThresholdTokens    := Integer(Obj.GetInt('threshold_tokens',     Compaction.ThresholdTokens));
      Compaction.RetainBudgetTokens := Integer(Obj.GetInt('retain_budget_tokens', Compaction.RetainBudgetTokens));
      Compaction.KeepRecentTurns    := Integer(Obj.GetInt('recent_turns',         Compaction.KeepRecentTurns));
      Compaction.SummaryBudget      := Integer(Obj.GetInt('summary_budget',       Compaction.SummaryBudget));
    finally
      Obj.Free;
    end;
    RenderMarkdown      := Root.GetBool('render_markdown',       RenderMarkdown);
    VectorSearchEnabled := Root.GetBool('vector_search_enabled', VectorSearchEnabled);
    RerankSearchEnabled := Root.GetBool('rerank_search_enabled', RerankSearchEnabled);
    RerankModel         := Root.GetStr('rerank_model', RerankModel);
    RerankBackend       := LowerCase(Trim(Root.GetStr('rerank_backend', RerankBackend)));
    if RerankBackend = '' then RerankBackend := 'auto';
    ToolOutputCap       := Integer(Root.GetInt('tool_output_cap', ToolOutputCap));
    StatsCollectionEnabled := Root.GetBool('stats_collection_enabled',
                                           StatsCollectionEnabled);
    CheckpointsEnabled  := Root.GetBool('checkpoints_enabled', CheckpointsEnabled);
    MemoryDistillEnabled := Root.GetBool('memory_distill_enabled', MemoryDistillEnabled);
    WorkflowsEnabled := Root.GetBool('workflows_enabled', WorkflowsEnabled);
    WorkflowsAutoApprove := Root.GetBool('workflows_auto_approve', WorkflowsAutoApprove);
    { Keep the "database" array verbatim; PasClaw.Tools.DB parses it. }
    Arr := Root.ChildArray('database');
    if Arr <> nil then DatabaseJSON := Arr.ToJSON;
    MemoryFactsBudget    := Root.GetInt('memory_facts_budget', MemoryFactsBudget);
    MemoryCoreBudgetBytes := Integer(Root.GetInt('memory_core_budget_bytes', MemoryCoreBudgetBytes));
    if MemoryCoreBudgetBytes < 0 then MemoryCoreBudgetBytes := 0;
    BackgroundModel      := Trim(Root.GetStr('background_model', BackgroundModel));
    Obj := Root.ChildObject('decisions');
    if Obj <> nil then
    try
      DecisionsChannel := Trim(Obj.GetStr('channel', DecisionsChannel));
      Arr := Obj.ChildArray('answer_from');
      if Arr <> nil then
      try
        SetLength(DecisionsAnswerFrom, Arr.Count);
        for i := 0 to Arr.Count - 1 do
          DecisionsAnswerFrom[i] := Trim(Arr.ItemStr(i, ''));
      finally
        Arr.Free;
      end;
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('teams');
    if Obj <> nil then
    try
      TeamsClaimLeaseMinutes := Integer(Obj.GetInt('claim_lease_minutes',
                                                   TeamsClaimLeaseMinutes));
      if TeamsClaimLeaseMinutes < 1 then TeamsClaimLeaseMinutes := 1;
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('verification');
    if Obj <> nil then
    try
      Verification.ScenariosDir := Trim(Obj.GetStr('scenarios', Verification.ScenariosDir));
      Verification.MaxRounds    := Integer(Obj.GetInt('max_rounds', Verification.MaxRounds));
      if Verification.MaxRounds < 1 then Verification.MaxRounds := 1;
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('guide');
    if Obj <> nil then
    begin
      GuideWarn := TStringList.Create;
      try
        ApplyGuideJSON(Guide, Obj, GuideWarn);
        for GuideWarnIdx := 0 to GuideWarn.Count - 1 do
          LogWarn('config: %s', [GuideWarn[GuideWarnIdx]]);
      finally
        GuideWarn.Free;
        Obj.Free;
      end;
    end;
    Obj := Root.ChildObject('decision_models');
    if Obj <> nil then
    try
      LoadDecisionModelsConfig(Obj, DecisionModels);
    finally
      Obj.Free;
    end;
    ShellTimeoutSec      := Integer(Root.GetInt('shell_timeout_sec', ShellTimeoutSec));
    if ShellTimeoutSec < 0 then ShellTimeoutSec := 0;
    Obj := Root.ChildObject('execute_code');
    if Obj <> nil then
    try
      ExecuteCodeDefaultLang := NormalizeCodeLang(Obj.GetStr('default_lang', ExecuteCodeDefaultLang));
      if ExecuteCodeDefaultLang = '' then ExecuteCodeDefaultLang := 'auto';
    finally
      Obj.Free;
    end;
    BackgroundJobsMax    := Integer(Root.GetInt('background_jobs_max', BackgroundJobsMax));
    if BackgroundJobsMax < 1 then BackgroundJobsMax := 1;
    Arr := Root.ChildArray('permissions');
    if Arr <> nil then
    try
      Permissions := ParsePermissionRules(Arr.ToJSON, 'config');
    finally
      Arr.Free;
    end;
    PermissionsAskTimeoutSec := Integer(Root.GetInt('permissions_ask_timeout_sec', PermissionsAskTimeoutSec));
    if PermissionsAskTimeoutSec < 1 then PermissionsAskTimeoutSec := 1;
    if Root.Has('permissions_ask_before') then
    begin
      { A value that is not one of the three keeps the level in force:
        a typo must not quietly become "never". }
      if ParseAskBefore(Root.GetStr('permissions_ask_before', ''), AskLevel) then
      begin
        PermissionsAskBefore := AskLevel;
        PermissionsAskBeforeSet := True;
      end
      else
        LogWarn('config: permissions_ask_before "%s" is not important, always or never -- keeping "%s"',
                [Root.GetStr('permissions_ask_before', ''), AskBeforeName(PermissionsAskBefore)]);
    end;
    Obj := Root.ChildObject('worktree');
    if Obj <> nil then
    try
      Worktree.Enabled   := Obj.GetBool('enabled', Worktree.Enabled);
      Worktree.Directory := Trim(Obj.GetStr('directory', Worktree.Directory));
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('cli');
    if Obj <> nil then
    try
      Cli.Attach := LowerCase(Trim(Obj.GetStr('attach', Cli.Attach)));
      if (Cli.Attach <> 'on') and (Cli.Attach <> 'auto') then Cli.Attach := 'off';
    finally
      Obj.Free;
    end;
    Arr := Root.ChildArray('instructions');
    if Arr <> nil then
    try
      SetLength(Instructions, Arr.Count);
      for i := 0 to Arr.Count - 1 do Instructions[i] := Trim(Arr.ItemStr(i, ''));
    finally
      Arr.Free;
    end;
    Obj := Root.ChildObject('sessions');
    if Obj <> nil then
    try
      SessionsCleanupDays := Integer(Obj.GetInt('cleanup_days', SessionsCleanupDays));
      if SessionsCleanupDays < 0 then SessionsCleanupDays := 0;
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('maintenance');
    if Obj <> nil then
    try
      Maintenance.KeepSupersededDays := Integer(Obj.GetInt('keep_superseded_days', Maintenance.KeepSupersededDays));
      Maintenance.UnusedSkillDays    := Integer(Obj.GetInt('unused_skill_days',    Maintenance.UnusedSkillDays));
      Maintenance.ChatImagesDays     := Integer(Obj.GetInt('chat_images_days',     Maintenance.ChatImagesDays));
      if Maintenance.ChatImagesDays < 1 then Maintenance.ChatImagesDays := 1;
      Maintenance.Review             := Obj.GetBool('review', Maintenance.Review);
      Maintenance.Backup             := Obj.GetBool('backup', Maintenance.Backup);
      Maintenance.Auto               := Obj.GetBool('auto', Maintenance.Auto);
      Maintenance.At                 := Trim(Obj.GetStr('at', Maintenance.At));
      if Maintenance.At = '' then Maintenance.At := DefaultMaintenanceAt;
    finally
      Obj.Free;
    end;
    Obj := Root.ChildObject('backup');
    if Obj <> nil then
    try
      Backup.Dir         := Obj.GetStr('dir', Backup.Dir);
      Backup.KeepDaily   := Integer(Obj.GetInt('keep_daily',   Backup.KeepDaily));
      Backup.KeepWeekly  := Integer(Obj.GetInt('keep_weekly',  Backup.KeepWeekly));
      Backup.KeepMonthly := Integer(Obj.GetInt('keep_monthly', Backup.KeepMonthly));
      Backup.IncludeSecrets := Obj.GetBool('include_secrets', Backup.IncludeSecrets);
    finally
      Obj.Free;
    end;
    CheckpointsKeepLast := Integer(Root.GetInt('checkpoints_keep_last',
                                                CheckpointsKeepLast));
    PromptwareEnabled   := Root.GetBool('promptware_enabled', PromptwareEnabled);
    OrientTaskAware     := Root.GetBool('orient_task_aware',  OrientTaskAware);
    CondenseReversible  := Root.GetBool('condense_reversible', CondenseReversible);
    HashlineEnabled     := Root.GetBool('hashline_enabled',    HashlineEnabled);

    Obj := Root.ChildObject('heartbeat');
    if Obj <> nil then
    try
      Heartbeat.Enabled      := Obj.GetBool('enabled',       Heartbeat.Enabled);
      Heartbeat.IntervalMins := Integer(Obj.GetInt('interval_mins',
                                                    Heartbeat.IntervalMins));
      Heartbeat.ContentPath  := Obj.GetStr('content_path', Heartbeat.ContentPath);
      Heartbeat.Channel      := Obj.GetStr('channel',      Heartbeat.Channel);
    finally
      Obj.Free;
    end;

    { shell_backend: a single string at the top level. Unknown
      values fall back to local rather than failing -- a future
      "ssh" string written by a newer PasClaw shouldn't brick an
      older binary's startup. }
    case IndexStr(LowerCase(Trim(Root.GetStr('shell_backend', ''))),
                  ['', 'local', 'docker']) of
      0, 1: ShellBackend := sbLocal;
      2:    ShellBackend := sbDocker;
    else
      ShellBackend := sbLocal;
    end;

    Obj := Root.ChildObject('shell_backend_docker');
    if Obj <> nil then
    try
      ShellBackendDocker.Image      := Obj.GetStr('image',      ShellBackendDocker.Image);
      ShellBackendDocker.Network    := Obj.GetStr('network',    ShellBackendDocker.Network);
      ShellBackendDocker.User       := Obj.GetStr('user',       ShellBackendDocker.User);
      ShellBackendDocker.Privileged := Obj.GetBool('privileged', ShellBackendDocker.Privileged);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('auto_router');
    if Obj <> nil then
    try
      AutoRouter.Enabled       := Obj.GetBool('enabled',         AutoRouter.Enabled);
      AutoRouter.EasyProvider  := Obj.GetStr ('easy_provider',   AutoRouter.EasyProvider);
      AutoRouter.EasyModel     := Obj.GetStr ('easy_model',      AutoRouter.EasyModel);
      AutoRouter.EasyMaxTokens := Integer(Obj.GetInt('easy_max_tokens',
                                          AutoRouter.EasyMaxTokens));
      { Structural-score weights. Each field defaults to whatever Create
        already set (DefaultAutoRouterWeights), so a partial weights object
        only overrides the keys it names. }
      Sub := Obj.ChildObject('weights');
      if Sub <> nil then
      try
        AutoRouter.Weights.Tokens       := Sub.GetFloat('tokens',         AutoRouter.Weights.Tokens);
        AutoRouter.Weights.CodeFence    := Sub.GetFloat('code_fence',     AutoRouter.Weights.CodeFence);
        AutoRouter.Weights.ListItem     := Sub.GetFloat('list_item',      AutoRouter.Weights.ListItem);
        AutoRouter.Weights.Heading      := Sub.GetFloat('heading',        AutoRouter.Weights.Heading);
        AutoRouter.Weights.HardKeyword  := Sub.GetFloat('hard_keyword',   AutoRouter.Weights.HardKeyword);
        AutoRouter.Weights.EasyKeyword  := Sub.GetFloat('easy_keyword',   AutoRouter.Weights.EasyKeyword);
        AutoRouter.Weights.WriteRunTool := Sub.GetFloat('write_run_tool', AutoRouter.Weights.WriteRunTool);
        AutoRouter.Weights.Bias         := Sub.GetFloat('bias',           AutoRouter.Weights.Bias);
        AutoRouter.Weights.Threshold    := Sub.GetFloat('threshold',      AutoRouter.Weights.Threshold);
      finally
        Sub.Free;
      end;
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('self_improving_skills');
    if Obj <> nil then
    try
      SelfImprovingSkills.SelfManage :=
        Obj.GetBool('self_manage', SelfImprovingSkills.SelfManage);
      SelfImprovingSkills.ProgressiveDisclosure :=
        Obj.GetBool('progressive_disclosure', SelfImprovingSkills.ProgressiveDisclosure);
      SelfImprovingSkills.AutoApprove :=
        Obj.GetBool('auto_approve', SelfImprovingSkills.AutoApprove);
      Arr := Obj.ChildArray('guard_deny');
      if Arr <> nil then
      begin
        SetLength(SelfImprovingSkills.GuardDeny, Arr.Count);
        for i := 0 to Arr.Count - 1 do
          SelfImprovingSkills.GuardDeny[i] := Arr.ItemStr(i, '');
        Arr.Free;
      end;
      Sub := Obj.ChildObject('distiller');
      if Sub <> nil then
      try
        SelfImprovingSkills.Distiller.Enabled :=
          Sub.GetBool('enabled', SelfImprovingSkills.Distiller.Enabled);
        SelfImprovingSkills.Distiller.MinToolCalls :=
          Integer(Sub.GetInt('min_tool_calls', SelfImprovingSkills.Distiller.MinToolCalls));
        SelfImprovingSkills.Distiller.Model :=
          Sub.GetStr('model', SelfImprovingSkills.Distiller.Model);
      finally
        Sub.Free;
      end;
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('anthropic_server_tools');
    if Obj <> nil then
    try
      AnthropicServerTools.WebSearch :=
        Obj.GetBool('web_search', AnthropicServerTools.WebSearch);
      AnthropicServerTools.WebSearchMaxUses :=
        Obj.GetInt('web_search_max_uses', AnthropicServerTools.WebSearchMaxUses);
      AnthropicServerTools.WebFetch :=
        Obj.GetBool('web_fetch', AnthropicServerTools.WebFetch);
      AnthropicServerTools.WebFetchMaxUses :=
        Obj.GetInt('web_fetch_max_uses', AnthropicServerTools.WebFetchMaxUses);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('openai_server_tools');
    if Obj <> nil then
    try
      OpenAIServerTools.WebSearch :=
        Obj.GetBool('web_search', OpenAIServerTools.WebSearch);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('gemini_server_tools');
    if Obj <> nil then
    try
      GeminiServerTools.GoogleSearch :=
        Obj.GetBool('google_search', GeminiServerTools.GoogleSearch);
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('advisor');
    if Obj <> nil then
    try
      Advisor.Provider := Trim(Obj.GetStr('provider', Advisor.Provider));
      Advisor.Model    := Trim(Obj.GetStr('model',    Advisor.Model));
      Advisor.MaxCallsPerTurn :=
        Integer(Obj.GetInt('max_calls_per_turn', Advisor.MaxCallsPerTurn));
      Advisor.MaxContextChars :=
        Integer(Obj.GetInt('max_context_chars', Advisor.MaxContextChars));
    finally
      Obj.Free;
    end;

    Obj := Root.ChildObject('stream_reliability');
    if Obj <> nil then
    try
      StreamReliability.EmptyRetryAttempts :=
        Integer(Obj.GetInt('empty_retry_attempts',  StreamReliability.EmptyRetryAttempts));
      StreamReliability.EmptyRetryBackoffMs :=
        Integer(Obj.GetInt('empty_retry_backoff_ms', StreamReliability.EmptyRetryBackoffMs));
      StreamReliability.StreamIdleTimeoutMs :=
        Integer(Obj.GetInt('stream_idle_timeout_ms', StreamReliability.StreamIdleTimeoutMs));
      StreamReliability.ToolCallRepairEnabled :=
        Obj.GetBool('tool_call_repair_enabled',     StreamReliability.ToolCallRepairEnabled);
    finally
      Obj.Free;
    end;

    Arr := Root.ChildArray('providers');
    if Arr <> nil then
    try
      SetLength(Providers, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          Providers[i].Name    := Item.GetStr('name',     '');
          Providers[i].Kind    := Item.GetStr('kind',     '');
          Providers[i].APIBase := Item.GetStr('api_base', '');
          Providers[i].APIKey  := Item.GetStr('api_key',  '');
          Providers[i].Model   := Item.GetStr('model',    '');
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    { Read the default before the servers so each entry's absent
      `codemode` resolves against the value THIS config sets. }
    MCPCodeModeDefault := Root.GetBool('mcp_codemode_default', MCPCodeModeDefault);
    Arr := Root.ChildArray('mcp_servers');
    if Arr <> nil then
    try
      SetLength(MCPServers, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          MCPServers[i].Name    := Item.GetStr ('name',    '');
          MCPServers[i].Cmd     := Item.GetStr ('cmd',     '');
          MCPServers[i].Args    := Item.GetStr ('args',    '');
          MCPServers[i].Env     := Item.GetStr ('env',     '');
          MCPServers[i].Enabled := Item.GetBool('enabled', True);
          MCPServers[i].CodeMode := Item.GetBool('codemode', MCPCodeModeDefault);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Arr := Root.ChildArray('crons');
    if Arr <> nil then
    try
      SetLength(Crons, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          Crons[i].Id            := Item.GetStr ('id',             '');
          Crons[i].Spec          := Item.GetStr ('spec',           '');
          Crons[i].Skill         := Item.GetStr ('skill',          '');
          Crons[i].Args          := Item.GetStr ('args',           '');
          Crons[i].Enabled       := Item.GetBool('enabled',        True);
          Crons[i].Workspace     := Item.GetStr ('workspace',      '');
          Crons[i].ChannelKind   := Item.GetStr ('channel_kind',   '');
          Crons[i].ChannelTarget := Item.GetStr ('channel_target', '');
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Arr := Root.ChildArray('skills');
    if Arr <> nil then
    try
      SetLength(Skills, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          Skills[i].Name    := Item.GetStr ('name',    '');
          Skills[i].Source  := Item.GetStr ('source',  '');
          Skills[i].Enabled := Item.GetBool('enabled', True);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Arr := Root.ChildArray('channels');
    if Arr <> nil then
    try
      SetLength(Channels, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          Channels[i].Name   := Item.GetStr('name',   '');
          Channels[i].Kind   := Item.GetStr('kind',   '');
          (* Accept "url" as an alias -- the Cmd.Post header has long
             documented channels entries as objects with name/kind/url
             keys, so configs written against that doc shape keep
             working. (Paren-star comment: the literal braces in the
             JSON shape would close a curly-brace comment early.) *)
          Channels[i].Target := Item.GetStr('target', '');
          if Channels[i].Target = '' then
            Channels[i].Target := Item.GetStr('url', '');
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Arr := Root.ChildArray('subagents');
    if Arr <> nil then
    try
      SetLength(Subagents, Arr.Count);
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          Subagents[i].Name         := Item.GetStr('name',          '');
          Subagents[i].Description  := Item.GetStr('description',   '');
          Subagents[i].SystemPrompt := Item.GetStr('system_prompt', '');
          Subagents[i].Model        := Item.GetStr('model',         '');
          Subagents[i].MaxIter      := Item.GetInt('max_iterations', 0);
          Subagents[i].Mode         := LowerCase(Trim(Item.GetStr('mode', '')));
          if Item.GetBool('report', True) then Subagents[i].Report := ''
          else Subagents[i].Report := 'off';
          Subagents[i].Persona      := Trim(Item.GetStr('persona', ''));
          ToolsArr := Item.ChildArray('tools');
          if ToolsArr <> nil then
          try
            SetLength(Subagents[i].Tools, ToolsArr.Count);
            for j := 0 to ToolsArr.Count - 1 do
              Subagents[i].Tools[j] := ToolsArr.ItemStr(j);
          finally
            ToolsArr.Free;
          end;
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    SubagentsEnabled := Root.GetBool('subagents_enabled', SubagentsEnabled);
  finally
    Root.Free;
  end;
end;

function GetHome: string;
var
  H: string;
begin
  H := GetEnvironmentVariable(EnvHome);
  if H <> '' then Exit(H);
  Result := JoinPath(HomeDir, '.pasclaw');
end;

function ResolveScenariosDir(Cfg: TConfig): string;
begin
  Result := '';
  if (Cfg = nil) or (Trim(Cfg.Verification.ScenariosDir) = '') then Exit;
  Result := Trim(Cfg.Verification.ScenariosDir);
  {$IFDEF MSWINDOWS}
  if not (((Length(Result) >= 2) and (Result[2] = ':')) or (Result[1] = '\') or (Result[1] = '/')) then
  {$ELSE}
  if Result[1] <> '/' then
  {$ENDIF}
    Result := JoinPath(GetHome, Result);
  Result := ExcludeTrailingPathDelimiter(ExpandFileName(Result));
end;

function BackgroundModelFor(Cfg: TConfig): string;
begin
  Result := '';
  if Cfg = nil then Exit;
  Result := Trim(Cfg.BackgroundModel);
  if Result = '' then Result := Trim(Cfg.FastModel);
end;

function BackgroundModelOn(Cfg: TConfig; const ActiveProviderName: string): string;
var
  Active, DefName, DefKind: string;
  i: Integer;
begin
  Result := '';
  if Cfg = nil then Exit;
  Active := LowerCase(Trim(ActiveProviderName));
  DefName := LowerCase(Trim(Cfg.DefaultProvider));
  if (Active <> '') and (Active <> DefName) then
  begin
    { Not the entry name; maybe the kind (what GetName returns). }
    DefKind := '';
    for i := 0 to High(Cfg.Providers) do
      if SameText(Cfg.Providers[i].Name, Cfg.DefaultProvider) then
      begin
        DefKind := LowerCase(Trim(Cfg.Providers[i].Kind));
        if DefKind = '' then DefKind := LowerCase(Trim(Cfg.Providers[i].Name));
        Break;
      end;
    if Active <> DefKind then Exit;
  end;
  Result := BackgroundModelFor(Cfg);
end;

function ModelOr(const Preferred, Fallback: string): string;
begin
  if Trim(Preferred) <> '' then Result := Trim(Preferred) else Result := Fallback;
end;

function GetConfigPath: string;
var
  Override_: string;
begin
  Override_ := GetEnvironmentVariable(EnvConfig);
  if Override_ <> '' then Exit(Override_);
  Result := JoinPath(GetHome, 'config.json');
end;

function LoadConfig: TConfig;
begin
  Result := LoadConfig('');
end;

function LoadConfigAsWritten: TConfig;
begin
  Result := TConfig.Create;
  if not FileExists(GetConfigPath) then Exit;
  try
    Result.FromJSON(ReadFileText(GetConfigPath));
  except
    on E: Exception do
      LogWarn('config: %s could not be read (%s) -- defaults used', [GetConfigPath, E.Message]);
  end;
end;

procedure MarkOnboarded(C: TConfig; const Client: string);
begin
  C.OnboardedAt := NowIsoUtc;
  C.OnboardedBy := Client;
end;

function LoadConfigLayers(const ProfileOverride: string; ApplyGlobals: Boolean): TConfig; forward;

function LoadConfig(const ProfileOverride: string): TConfig;
begin
  Result := LoadConfigLayers(ProfileOverride, True);
end;

function LoadConfigNoGlobals(const ProfileOverride: string): TConfig;
begin
  Result := LoadConfigLayers(ProfileOverride, False);
end;

function LoadConfigLayers(const ProfileOverride: string; ApplyGlobals: Boolean): TConfig;
var
  Path, S, ProfileName, PErr, B, RawDb, RawGuide: string;
  Bodies: TProfileBodyArray;
  i: Integer;
  HasConfigFile: Boolean;
  RawRoot, RawGuideObj: TJsonObject;
  RawArr: TJsonArray;
begin
  Result := TConfig.Create;
  Path := GetConfigPath;
  S := '';
  RawGuide := '';
  RawDb := '';
  HasConfigFile := FileExists(Path);
  try
    if HasConfigFile then
    begin
      S := ReadFileText(Path);
      { Capture the "database" section from the RAW file, BEFORE env expansion,
        so env-marker placeholders (not the resolved secrets) are what round-
        trips back to disk on the next SaveConfig. }
      try RawRoot := TJsonObject.Parse(S); except RawRoot := nil; end;
      if RawRoot <> nil then
      try
        RawArr := RawRoot.ChildArray('database');
        if RawArr <> nil then RawDb := RawArr.ToJSON;
        RawGuideObj := RawRoot.ChildObject('guide');
        if RawGuideObj <> nil then
        try
          RawGuide := RawGuideObj.ToJSON;
        finally
          RawGuideObj.Free;
        end;
      finally
        RawRoot.Free;
      end;
      (* Resolve ${VAR_NAME} markers BEFORE FromJSON parses. Lets
         operators keep API keys / bearer tokens / webhook URLs in
         the environment and reference them by name from config.json
         the same way openclaw's templates work. Unset env vars
         leave the literal marker in place so config-back-from-disk
         diagnostics still show which variable didn't resolve. *)
      S := ExpandEnvVarsInJSON(S);
    end;

    (* Profile resolution (PR #291). Selection precedence:
         1. ProfileOverride (CLI --profile)
         2. PASCLAW_PROFILE env var
         3. "profile" field in config.json (when one exists)
         4. None
       Lives OUTSIDE the FileExists guard so a fresh deploy that has
       no config.json yet still honours --profile / PASCLAW_PROFILE
       (Codex P2 on PR #291). When a profile name resolves, apply
       the ancestor chain + the profile body via TConfig.FromJSON
       BEFORE the operator's own config.json -- so explicit user
       fields win. FromJSON is merge-style (every GetX call defaults
       to the current TConfig value), so multiple applies layer
       cleanly. *)
    (* The whole chain lives in ResolveProfileName so a caller that needs
       to know what this process resolved (the gateway, warning that a
       runtime workspace switch wants a profile it cannot adopt in flight)
       reads the same answer instead of re-implementing the order. It
       includes the workspace -> profile binding: a workspace may name the
       profile it works under ("business B uses the b-corp keys"), stored
       as config.json's workspace_profiles object, below the explicit
       selectors and above the global "profile" field. *)
    if HasConfigFile then
      ProfileName := ResolveProfileName(S, ProfileOverride)
    else
      ProfileName := ResolveProfileName('', ProfileOverride);
    if ProfileName <> '' then
    begin
      if ResolveProfileBodies(GetHome, ProfileName, Bodies, PErr) then
      begin
        { Only claim the profile once its layers actually applied -- an
          unknown name falls back to defaults + config.json, and reporting
          it as active would make the session stamp a lie. }
        Result.ProfileName := ProfileName;
        for i := 0 to High(Bodies) do
        begin
          B := ExpandEnvVarsInJSON(Bodies[i]);
          try
            Result.FromJSON(B);
          except
            on E: Exception do
              LogWarn('config: profile "%s" layer %d apply failed: %s',
                      [ProfileName, i, E.Message]);
          end;
        end;
        { a profile's level is not the operator's own: see the field }
        Result.PermissionsAskBeforeSet := False;
        { Say this once per process, not once per LoadConfig. A gateway
          boot calls LoadConfig from several independent subsystems
          (sandbox repoint, tool registry, KB index, ...), each of which
          re-resolves the same profile -- so the unguarded line printed
          the identical fact four times before the banner, which reads
          as four events rather than one. Re-log only when the resolved
          profile or its layer count actually changes, so a genuine
          mid-run profile switch is still reported. }
        if (GLoggedProfile <> ProfileName) or
           (GLoggedProfileLayers <> Length(Bodies)) then
        begin
          GLoggedProfile       := ProfileName;
          GLoggedProfileLayers := Length(Bodies);
          LogInfo('config: profile "%s" applied (%d layer(s))',
                  [ProfileName, Length(Bodies)]);
        end;
      end
      else
        LogWarn('config: %s -- using defaults + config.json only', [PErr]);
    end;

    if HasConfigFile then
    begin
      try
        Result.FromJSON(S);
      except
        on E: Exception do
          { Bad config: keep defaults rather than aborting CLI startup. }
          ;
      end;
    end;
    { The operator file's pre-expansion database section is the one we persist. }
    Result.DatabaseRawJSON := RawDb;
    Result.GuideRawJSON := RawGuide;
  finally
    { Propagate config-derived process globals. Centralised in
      ApplyConfigGlobals so code-driven embedders (no LoadConfig) can run
      the exact same side effects. }
    if ApplyGlobals then
      ApplyConfigGlobals(Result);
  end;
end;

procedure ApplyConfigGlobals(C: TConfig);
begin
  if C = nil then Exit;
  { Propagate the promptware off-switch -- the scan module's process-global
    flag must not drift from config. PasClaw.Promptware is a leaf unit
    (SysUtils + Logger only); keep it that way or this import becomes a cycle. }
  SetPromptwareEnabled(C.PromptwareEnabled);
  { Symmetric propagation of the reversible-condensation flag -- OutputCache
    holds the same process-global mirror. }
  SetCondenseReversible(C.CondenseReversible);
  SetLimitWrapUpEnabled(C.MaxIterationsWrapUp);
  SetRepeatReadSkipEnabled(C.RepeatReadSkip);
  SetReadStreakNudgeDefault(C.ReadStreakNudge);
  (* The TOOL shells' wall-clock bound: shell_exec, execute_code and
     shell skills. Stored here, applied by the *ViaBackend wrappers in
     PasClaw.Shell.Backend that those three run through -- deliberately
     not by RunOneShot itself, which is also how an app build and a
     benchmark agent are spawned and which must not inherit a shell
     command's bound. *)
  SetShellToolTimeoutMs(C.ShellTimeoutSec * 1000);
  { What execute_code writes in when the model gives no `lang`. }
  SetExecuteCodeDefaultLang(C.ExecuteCodeDefaultLang);
  { The thinking level a main agent loop starts from (ApplyThinkingConfig). }
  SetConfiguredThinkingLevel(C.Thinking);
  { How long a model request waits for the next bytes of its answer. }
  SetProviderTimeoutSeconds(C.ProviderTimeoutSec);
  { The permission rule list is read at every tool dispatch, on whichever
    thread dispatches, so it is a locked process-global in
    PasClaw.Permissions rather than a field threaded through every loop
    config. The policies file beside config.json is loaded here too and
    re-read on its own when its mtime moves. }
  SetPermissionRules(C.Permissions);
  SetAskBeforeLevel(C.PermissionsAskBefore);
  LoadPolicyFile(GetHome);
  { Reranker: which cross-encoder to load + whether retrieval reranks. The
    /v1/rerank endpoint and the memory_search rerank stage both read these
    process-globals, so this chokepoint keeps them in sync with config.json. }
  SetLocalRerankModel(C.RerankModel);
  SetRerankSearchEnabled(C.RerankSearchEnabled);
  { OpenTelemetry traces. No-op when diagnostics.otel.enabled is False AND
    the OTEL_EXPORTER_OTLP_ENDPOINT env var is unset -- so single-shot CLI
    commands like `pasclaw status` pay nothing for the wiring. }
  InitOtelFromConfig(C);
  { Gateway bearer-token env override. Populates the module-level
    GEnvGatewayToken; does NOT mutate C.Gateway.Token, so SaveConfig ->
    ToJSON never persists an env-only secret into config.json.
    PASCLAW_GATEWAY_TOKEN is PasClaw's prefix; we also honour
    OPENCLAW_GATEWAY_TOKEN for openclaw-compat. PASCLAW_ wins when both are
    set. Codex P2 on PR #246. }
  if GetEnvironmentVariable('PASCLAW_GATEWAY_TOKEN') <> '' then
    GEnvGatewayToken := GetEnvironmentVariable('PASCLAW_GATEWAY_TOKEN')
  else if GetEnvironmentVariable('OPENCLAW_GATEWAY_TOKEN') <> '' then
    GEnvGatewayToken := GetEnvironmentVariable('OPENCLAW_GATEWAY_TOKEN')
  else
    GEnvGatewayToken := '';
end;

threadvar
  { Per-THREAD borrowed (not owned) reference; nil on every thread unless the
    tool loop published the run's config via SetActiveConfig. Thread-local on
    purpose: tool dispatch runs on the loop thread (serial/mutating tools) and
    on short-lived worker threads (parallel read-only tools), and two live
    components (one TPasClawAgent + one TPasClawServer) may run loops
    concurrently -- a single process-global would let them stomp each other.
    RunToolLoop's DispatchOneToolCall sets this from TToolLoopConfig.ActiveConfig
    around each tool call, so it's scoped to exactly the dispatching thread for
    exactly that call. See the interface comment. }
  GActiveConfig: TConfig;

procedure SetActiveConfig(C: TConfig);
begin
  GActiveConfig := C;
end;

var
  GLimitWrapUp: Boolean = True;

procedure SetLimitWrapUpEnabled(AEnabled: Boolean);
begin
  GLimitWrapUp := AEnabled;
end;

function LimitWrapUpEnabled: Boolean;
begin
  Result := GLimitWrapUp;
end;

var
  GRepeatReadSkip: Boolean = True;
  GReadStreakNudge: Integer = 10;

procedure SetRepeatReadSkipEnabled(AEnabled: Boolean);
begin
  GRepeatReadSkip := AEnabled;
end;

function RepeatReadSkipEnabled: Boolean;
begin
  Result := GRepeatReadSkip;
end;

procedure SetReadStreakNudgeDefault(N: Integer);
begin
  if N < 0 then N := 0;
  GReadStreakNudge := N;
end;

function ReadStreakNudgeDefault: Integer;
begin
  Result := GReadStreakNudge;
end;

function ResolveMaxIterations(FlagSet: Boolean; FlagValue, ConfigValue,
  BuiltIn: Integer): Integer;
begin
  if FlagSet then Result := FlagValue
  else if ConfigValue > 0 then Result := ConfigValue
  else Result := BuiltIn;
  if Result < 1 then Result := 1;
end;

function ValidMaxIterations(V: Int64): Boolean;
begin
  Result := (V >= 0) and (V <= MaxIterationsCeiling);
end;

function LoadEffectiveConfig: TConfig;
begin
  if GActiveConfig = nil then
  begin
    { No embedder override -- disk path, identical to a direct LoadConfig
      (env + profile + config.json, with config-globals applied). }
    Result := LoadConfig;
    Exit;
  end;
  { Hand back a fresh deep copy of the in-memory config so the caller can
    Free it as usual and any later mutation of the live config is reflected
    on the next call. ToJSON/FromJSON round-trips every persisted field
    (providers + keys, web_search, channels, sandbox, ...). }
  Result := TConfig.Create;
  try
    Result.FromJSON(GActiveConfig.ToJSON);
  except
    on E: Exception do
    begin
      { Defensive: never fail a tool call over a clone hiccup -- fall back
        to the disk path. }
      FreeAndNil(Result);
      Result := LoadConfig;
    end;
  end;
end;

function LooksLikeUnresolvedTemplate(const S: string): Boolean; forward;

function GetEffectiveGatewayToken(const C: TConfig): string;
begin
  if GEnvGatewayToken <> '' then
    Result := GEnvGatewayToken
  else if LooksLikeUnresolvedTemplate(C.Gateway.Token) then
    Result := ''          { unset: no token, never the marker's text }
  else
    Result := C.Gateway.Token;
end;

function LooksLikeUnresolvedTemplate(const S: string): Boolean;
(* Heuristic: matches the literal `${...}` shape ExpandEnvVarsInJSON
   leaves behind when an env var referenced by config.json isn't set.
   No real bearer token would ever be generated in this shape (operators
   pull from `openssl rand -hex 32` / a password manager / DO's secret
   form), so the false-positive risk is zero in practice. *)
var
  n: Integer;
begin
  n := Length(S);
  Result := (n >= 4) and (S[1] = '$') and (S[2] = '{') and (S[n] = '}');
end;

function GatewayTokenPrefix(const Tok: string): string;
(* First 4 chars + `...` when long enough to keep the prefix from
   leaking too much of a short token. Pure display helper; never
   handed to the comparison path. *)
begin
  if Length(Tok) >= 8 then
    Result := Copy(Tok, 1, 4) + '...'
  else
    Result := '<short>';
end;

function GatewayAuthState(const C: TConfig): TGatewayAuthState;
(* Decided by the token the middleware actually compares against, so the
   two cannot disagree. *)
begin
  if GetEffectiveGatewayToken(C) = '' then
    Result := gasOpen
  else
    Result := gasRequired;
end;

function NoTokenExposure(const BindAddr: string): string;
var
  A: string;
begin
  A := LowerCase(Trim(BindAddr));
  if (A = '') or (A = 'localhost') or (A = '::1') or (A = '[::1]') or
     (Copy(A, 1, 4) = '127.') then
    Result := '/v1/* and /mcp answer any client on this machine with no ' +
              'bearer (web pages from other sites are refused)'
  else
    Result := Format('the gateway listens on %s, so /v1/* and /mcp -- ' +
                     'shell and files included -- answer ANY client that ' +
                     'can reach it, with no bearer (only web pages from ' +
                     'other sites are refused)', [BindAddr]);
end;

function DescribeGatewayAuthState(const C: TConfig;
                                  const BindAddr: string): string;
var
  Tok, Source: string;
begin
  if GEnvGatewayToken <> '' then
  begin
    Tok    := GEnvGatewayToken;
    Source := 'env';
  end
  else if C.Gateway.Token <> '' then
  begin
    Tok    := C.Gateway.Token;
    Source := 'config.json';
  end
  else
  begin
    (* Mention both /v1/* (main API surface) and /mcp (the dedicated
       MCP companion listener at --mcp-port, plus the /v1/mcp/rpc
       in-main-port path) so operators understand the full exposure.
       Codex P2 on PR #255. *)
    (* Loopback without a token is the intended default (docs/security.md,
       Gateway bearer token), so this stays a warning and nothing changes;
       it only says where a token goes, since the line used to stop at what
       is exposed and leave the operator to find the setting. *)
    Result := 'gateway: bearer-token auth DISABLED -- no token ' +
              'configured; ' + NoTokenExposure(BindAddr) + '. To require one, ' +
              'set "gateway": {"token": "<secret>"} in config.json or ' +
              'PASCLAW_GATEWAY_TOKEN=<secret> in the environment';
    Exit;
  end;

  if LooksLikeUnresolvedTemplate(Tok) then
  begin
    Result := Format('gateway: bearer-token auth DISABLED -- gateway.token ' +
                     'is %s and that env var is not set; %s. Set the ' +
                     'variable to require a token', [Tok, NoTokenExposure(BindAddr)]);
    Exit;
  end;

  Result := Format('gateway: bearer-token auth ENABLED ' +
                   '(source=%s, token len=%d, prefix=%s)',
                   [Source, Length(Tok), GatewayTokenPrefix(Tok)]);
end;

function EnvSubstJsonEscape(const S: string): string;
(* Escape a substituted env value so the resulting JSON stays valid
   no matter what bytes the operator's env happens to contain. Same
   control-byte handling as PasClaw.Otel's JsonEscape (intentionally
   duplicated -- making PasClaw.Config depend on PasClaw.Otel for
   one helper would be backwards: Config is downstream of Otel).
   Used only for ${VAR_NAME} expansion below. *)
var
  i: Integer;
  c: Char;
  Sb: TStringBuilder;
begin
  Sb := TStringBuilder.Create;
  try
    for i := 1 to Length(S) do
    begin
      c := S[i];
      case c of
        '"':  Sb.Append('\"');
        '\':  Sb.Append('\\');
        #8:   Sb.Append('\b');
        #9:   Sb.Append('\t');
        #10:  Sb.Append('\n');
        #12:  Sb.Append('\f');
        #13:  Sb.Append('\r');
      else
        if Ord(c) < $20 then
          Sb.Append('\u00' + IntToHex(Ord(c), 2))
        else
          Sb.Append(c);
      end;
    end;
    Result := Sb.ToString;
  finally
    Sb.Free;
  end;
end;

function ExpandEnvVarsInJSON(const Body: string): string;
var
  i, j, n, NameStart: Integer;
  Sb: TStringBuilder;
  Name, Value: string;

  function IsFirstNameChar(c: Char): Boolean;
  begin
    Result := ((c >= 'A') and (c <= 'Z')) or (c = '_');
  end;

  function IsNameChar(c: Char): Boolean;
  begin
    Result := ((c >= 'A') and (c <= 'Z'))
           or ((c >= '0') and (c <= '9'))
           or (c = '_');
  end;

begin
  n := Length(Body);
  Sb := TStringBuilder.Create;
  try
    i := 1;
    while i <= n do
    begin
      if (Body[i] = '$') and (i + 1 <= n) and (Body[i + 1] = '{') then
      begin
        NameStart := i + 2;
        if (NameStart <= n) and IsFirstNameChar(Body[NameStart]) then
        begin
          j := NameStart + 1;
          while (j <= n) and IsNameChar(Body[j]) do Inc(j);
          if (j <= n) and (Body[j] = '}') then
          begin
            Name := Copy(Body, NameStart, j - NameStart);
            Value := GetEnvironmentVariable(Name);
            if Value <> '' then
              Sb.Append(EnvSubstJsonEscape(Value))
            else
              (* Unset / empty env: keep the literal ${VAR_NAME} in
                 the JSON so the operator can read config back and
                 see exactly which marker didn't resolve. FromJSON
                 accepts it as a normal string value. *)
              Sb.Append(Copy(Body, i, j + 1 - i));
            i := j + 1;
            Continue;
          end;
        end;
        (* Falls through: malformed ${...} -- missing closing brace,
           empty name, lowercase first char. Preserve verbatim so an
           accidental `$` in a value like a regex doesn't get eaten. *)
      end;
      Sb.Append(Body[i]);
      Inc(i);
    end;
    Result := Sb.ToString;
  finally
    Sb.Free;
  end;
end;

procedure SaveConfig(C: TConfig);
var
  Body: string;
  Root, Prev, Map: TJsonObject;
begin
  Body := C.ToJSON;
  (* Two keys of config.json are not TConfig's: active_workspace and
     workspace_profiles belong to PasClaw.Workspaces, which edits them in
     the raw file (`pasclaw workspace use` / `bind`, the clients' switch).
     Written from TConfig alone, every save dropped them -- a Settings save
     moved the running gateway back to workspace 1 behind the person, and
     forgot which profile each workspace works under. The file's own
     values are carried over; nothing else is touched. *)
  if FileExists(GetConfigPath) then
  begin
    Prev := nil;
    try
      Prev := TJsonObject.Parse(ReadFileText(GetConfigPath));
    except
      Prev := nil;   { an unreadable file has nothing to carry over }
    end;
    if (Prev <> nil) and (Prev.Has('active_workspace') or
                          (Prev.ChildObject('workspace_profiles') <> nil)) then
    try
      Root := TJsonObject.Parse(Body);
      try
        if Prev.Has('active_workspace') then
          Root.PutStr('active_workspace', Prev.GetStr('active_workspace', ''));
        if Prev.ChildObject('workspace_profiles') <> nil then
        begin
          Map := TJsonObject.Parse(Prev.ChildObject('workspace_profiles').ToJSON);
          Root.PutObject('workspace_profiles', Map);
        end;
        Body := Root.ToJSON;
      finally
        Root.Free;
      end;
    finally
      Prev.Free;
    end
    else
      Prev.Free;
  end;
  WriteFileTextAtomic(GetConfigPath, Body);
end;

{ Mask every non-empty value of a name -> value object whose values are all
  secrets (diagnostics.otel.headers). Takes ownership of Obj; nil is fine. }
procedure MaskObjectValues(Obj: TJsonObject);
var
  Keys: TStringList;
  i: Integer;
begin
  if Obj = nil then Exit;
  try
    Keys := Obj.Keys;
    try
      for i := 0 to Keys.Count - 1 do
        if Obj.GetStr(Keys[i], '') <> '' then
          Obj.PutStr(Keys[i], MaskedSecretPlaceholder);
    finally
      Keys.Free;
    end;
  finally
    Obj.Free;
  end;
end;

(* mcp_servers[].env is `KEY=value` pairs separated by `;`. The names are
   not the secret and the web UI edits the variables one by one, so only
   the VALUES are masked: "GITHUB_TOKEN=x;DEBUG=1" reads back as
   "GITHUB_TOKEN=•••;DEBUG=•••". An empty value stays empty (nothing to
   hide), and a part with no `=` is masked whole. *)
{ A + B, byte for byte. On FPC a plain + of strings with different
  codepage tags (this unit's literals vs the JSON parser's output) converts
  through the widestring manager, and without a UTF-8 one the mask's bytes
  become '?'. Delphi's UnicodeString has no such issue. }
function EnvCat(const A, B: string): string;
{$IFDEF FPC}
var
  R: RawByteString;
begin
  if B = '' then Exit(A);
  if A = '' then Exit(B);
  SetLength(R, Length(A) + Length(B));
  Move(A[1], R[1], Length(A));
  Move(B[1], R[Length(A) + 1], Length(B));
  Result := R;
end;
{$ELSE}
begin
  Result := A + B;
end;
{$ENDIF}

function MaskMCPEnv(const Env: string): string;
var
  Rest, Part: string;
  p: Integer;
begin
  Result := '';
  Rest := Env;
  while Rest <> '' do
  begin
    p := Pos(';', Rest);
    if p > 0 then begin Part := Copy(Rest, 1, p - 1); Rest := Copy(Rest, p + 1, MaxInt); end
    else begin Part := Rest; Rest := ''; end;
    Part := Trim(Part);
    if Part = '' then Continue;
    if Result <> '' then Result := EnvCat(Result, ';');
    p := Pos('=', Part);
    if p <= 1 then Result := EnvCat(Result, MaskedSecretPlaceholder)
    else if p = Length(Part) then Result := EnvCat(Result, Part)
    else Result := EnvCat(EnvCat(Result, Copy(Part, 1, p)), MaskedSecretPlaceholder);
  end;
end;

function MaskMCPArgs(const Cmd, Args: string): string;
var
  T, Lower: string;
  p, i: Integer;
  Scheme: Boolean;
begin
  Result := Args;
  T := Trim(Args);
  Lower := LowerCase(Trim(Cmd));
  if (T = '') or not ((Copy(Lower, 1, 7) = 'http://') or (Copy(Lower, 1, 8) = 'https://')) then Exit;
  if Pos('${', T) > 0 then Exit;
  p := Pos(' ', T);
  Scheme := p > 1;
  for i := 1 to p - 1 do
    if not CharInSet(T[i], ['A'..'Z', 'a'..'z', '-']) then Scheme := False;
  if Scheme then
    Result := EnvCat(Copy(T, 1, p), MaskedSecretPlaceholder)   { EnvCat: keeps the placeholder's bytes UTF-8 }
  else
    Result := MaskedSecretPlaceholder;
end;

function MaskConfigSecretsJSON(const JSON: string): string;
var
  Root, Item, Item2: TJsonObject;
  Arr: TJsonArray;
  i: Integer;
begin
  Result := '';
  { Parse raises on malformed input; "could not be redacted" is the
    caller's branch, not an exception. }
  try
    Root := TJsonObject.Parse(JSON);
  except
    Root := nil;
  end;
  if Root = nil then Exit;
  try
    Arr := Root.ChildArray('providers');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          if Item.GetStr('api_key', '') <> '' then
            Item.PutStr('api_key', MaskedSecretPlaceholder);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Arr := Root.ChildArray('mcp_servers');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          { env strings are KEY=value pairs -- anything from an API key to a
            bearer token. Every value is masked; the names stay (MaskMCPEnv). }
          if Item.GetStr('env', '') <> '' then
            Item.PutStr('env', MaskMCPEnv(Item.GetStr('env', '')));
          { an HTTP server's args are its Authorization header value }
          if Item.GetStr('args', '') <> '' then
            Item.PutStr('args', MaskMCPArgs(Item.GetStr('cmd', ''), Item.GetStr('args', '')));
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    Item := Root.ChildObject('gateway');
    if Item <> nil then
    try
      if Item.GetStr('token', '') <> '' then
        Item.PutStr('token', MaskedSecretPlaceholder);
    finally
      Item.Free;
    end;

    Item := Root.ChildObject('web_search');
    if Item <> nil then
    try
      if Item.GetStr('api_key', '') <> '' then
        Item.PutStr('api_key', MaskedSecretPlaceholder);
    finally
      Item.Free;
    end;

    { tts.replicate_api_key: the voice service's key. }
    Item := Root.ChildObject('tts');
    if Item <> nil then
    try
      if Item.GetStr('replicate_api_key', '') <> '' then
        Item.PutStr('replicate_api_key', MaskedSecretPlaceholder);
      if Item.GetStr('openai_api_key', '') <> '' then
        Item.PutStr('openai_api_key', MaskedSecretPlaceholder);
    finally
      Item.Free;
    end;

    { decision_models.backends[].api_key: a decision model vendor's key. }
    Item := Root.ChildObject('decision_models');
    if Item <> nil then
    try
      Arr := Item.ChildArray('backends');
      if Arr <> nil then
      try
        for i := 0 to Arr.Count - 1 do
        begin
          Item2 := Arr.ItemObject(i);
          if Item2 = nil then Continue;
          try
            if Item2.GetStr('api_key', '') <> '' then
              Item2.PutStr('api_key', MaskedSecretPlaceholder);
          finally
            Item2.Free;
          end;
        end;
      finally
        Arr.Free;
      end;
    finally
      Item.Free;
    end;

    { Outbound channel targets and cron channel targets are webhook URLs
      more often than not -- Slack, Discord, Teams and generic webhooks
      carry the credential in the URL. Treat the whole target as a secret. }
    Arr := Root.ChildArray('channels');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          if Item.GetStr('target', '') <> '' then
            Item.PutStr('target', MaskedSecretPlaceholder);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;
    Arr := Root.ChildArray('crons');
    if Arr <> nil then
    try
      for i := 0 to Arr.Count - 1 do
      begin
        Item := Arr.ItemObject(i);
        if Item = nil then Continue;
        try
          if Item.GetStr('channel_target', '') <> '' then
            Item.PutStr('channel_target', MaskedSecretPlaceholder);
        finally
          Item.Free;
        end;
      end;
    finally
      Arr.Free;
    end;

    { diagnostics.otel.headers go on every OTLP POST, and what people put
      there is the collector's credential (Authorization, x-honeycomb-team,
      DD-API-KEY). Keep the header names -- they say what is configured --
      and mask the values. }
    Item := Root.ChildObject('diagnostics');
    if Item <> nil then
    try
      Item2 := Item.ChildObject('otel');
      if Item2 <> nil then
      try
        MaskObjectValues(Item2.ChildObject('headers'));
      finally
        Item2.Free;
      end;
    finally
      Item.Free;
    end;

    Result := Root.ToJSON;
  finally
    Root.Free;
  end;
end;

function RestoreMaskedConfigSecrets(const EditedJSON, CurrentJSON: string): string;

  { Codepage-agnostic "is this the mask placeholder?" check. This unit has
    no UTF8 codepage directive, so the MaskedSecretPlaceholder literal is
    tagged with the default source codepage while the parser hands back the
    value tagged CP_NONE/CP_ACP -- a direct equality triggers a lossy
    conversion and can be unequal on FPC despite byte-identical UTF-8.
    Compare the raw bytes instead. (Delphi's string is UnicodeString, so a
    plain compare is already correct there.) }
  function IsMask(const S: string): Boolean;
  begin
    {$IFDEF FPC}
    Result := RawByteString(S) = RawByteString(MaskedSecretPlaceholder);
    {$ELSE}
    Result := S = MaskedSecretPlaceholder;
    {$ENDIF}
  end;

  { Find the item in Arr whose KeyField equals Key and return its String
    Field, or '' if no match. Used to pull a secret back from the current
    config when the edited body kept the placeholder. KeyField is 'name'
    for every list but crons, whose entries are identified by 'id'. }
  function LookupBy(Arr: TJsonArray; const KeyField, Key, Field: string): string;
  var
    j: Integer;
    It: TJsonObject;
  begin
    Result := '';
    if Arr = nil then Exit;
    for j := 0 to Arr.Count - 1 do
    begin
      It := Arr.ItemObject(j);
      if It = nil then Continue;
      try
        if It.GetStr(KeyField, '') = Key then
        begin
          Result := It.GetStr(Field, '');
          Exit;
        end;
      finally
        It.Free;
      end;
    end;
  end;

  { For each item in EdArr whose Field == placeholder, restore it from the
    item in CurArr with the same KeyField. }
  procedure RestoreArray(EdArr, CurArr: TJsonArray; const Field: string;
                         const KeyField: string = 'name');
  var
    i: Integer;
    It: TJsonObject;
  begin
    if EdArr = nil then Exit;
    for i := 0 to EdArr.Count - 1 do
    begin
      It := EdArr.ItemObject(i);
      if It = nil then Continue;
      try
        if IsMask(It.GetStr(Field, '')) then
          It.PutStr(Field, LookupBy(CurArr, KeyField, It.GetStr(KeyField, ''), Field));
      finally
        It.Free;
      end;
    end;
  end;

  { Does S hold the mask anywhere? Raw bytes, for IsMask's reason. }
  function HasMask(const S: string): Boolean;
  begin
    {$IFDEF FPC}
    Result := Pos(RawByteString(MaskedSecretPlaceholder), RawByteString(S)) > 0;
    {$ELSE}
    Result := Pos(MaskedSecretPlaceholder, S) > 0;
    {$ENDIF}
  end;

  { The value of variable Key in a `KEY=value;...` env string, '' if absent. }
  function EnvValueOf(const Env, Key: string): string;
  var
    Rest, Part: string;
    p: Integer;
  begin
    Result := '';
    Rest := Env;
    while Rest <> '' do
    begin
      p := Pos(';', Rest);
      if p > 0 then begin Part := Copy(Rest, 1, p - 1); Rest := Copy(Rest, p + 1, MaxInt); end
      else begin Part := Rest; Rest := ''; end;
      Part := Trim(Part);
      p := Pos('=', Part);
      if (p > 1) and (Copy(Part, 1, p - 1) = Key) then Exit(Copy(Part, p + 1, MaxInt));
    end;
  end;

  { mcp_servers[].env as MaskMCPEnv masks it: each `KEY=<mask>` takes the
    value of KEY in the current server's env. The bare mask (the whole
    string masked, as before per-variable masking) keeps the current env
    whole. A typed value goes as typed. }
  function RestoreMCPEnv(const Edited, Current: string): string;
  var
    Rest, Part: string;
    p: Integer;
  begin
    if IsMask(Trim(Edited)) then Exit(Current);
    Result := '';
    Rest := Edited;
    while Rest <> '' do
    begin
      p := Pos(';', Rest);
      if p > 0 then begin Part := Copy(Rest, 1, p - 1); Rest := Copy(Rest, p + 1, MaxInt); end
      else begin Part := Rest; Rest := ''; end;
      Part := Trim(Part);
      if Part = '' then Continue;
      p := Pos('=', Part);
      if (p > 1) and IsMask(Copy(Part, p + 1, MaxInt)) then
        Part := EnvCat(Copy(Part, 1, p), EnvValueOf(Current, Copy(Part, 1, p - 1)))
      else if IsMask(Part) then
        Continue;   { a masked part with no name: nothing to match it by }
      if Result <> '' then Result := EnvCat(Result, ';');
      Result := EnvCat(Result, Part);
    end;
  end;

  procedure RestoreMCPServers(Edited, Current: TJsonObject);
  var
    EdArr, CurArr: TJsonArray;
    i: Integer;
    It: TJsonObject;
  begin
    EdArr := Edited.ChildArray('mcp_servers');
    if EdArr = nil then Exit;
    CurArr := nil;
    try
      if Current <> nil then CurArr := Current.ChildArray('mcp_servers');
      for i := 0 to EdArr.Count - 1 do
      begin
        It := EdArr.ItemObject(i);
        if It = nil then Continue;
        try
          if HasMask(It.GetStr('env', '')) then
            It.PutStr('env', RestoreMCPEnv(It.GetStr('env', ''),
              LookupBy(CurArr, 'name', It.GetStr('name', ''), 'env')));
          { args come back masked whole ("Bearer •••"): keep the saved value }
          if HasMask(It.GetStr('args', '')) then
            It.PutStr('args', LookupBy(CurArr, 'name', It.GetStr('name', ''), 'args'));
        finally
          It.Free;
        end;
      end;
    finally
      if CurArr <> nil then CurArr.Free;
      EdArr.Free;
    end;
  end;

  { Restore the top-level array ArrKey's Field from Current, matched by
    KeyField. Owns nothing it does not free. }
  procedure RestoreTopArray(Edited, Current: TJsonObject;
                            const ArrKey, Field, KeyField: string);
  var
    EdArr, CurArr: TJsonArray;
  begin
    EdArr := Edited.ChildArray(ArrKey);
    if EdArr = nil then Exit;
    try
      if Current <> nil then CurArr := Current.ChildArray(ArrKey) else CurArr := nil;
      try
        RestoreArray(EdArr, CurArr, Field, KeyField);
      finally
        if CurArr <> nil then CurArr.Free;
      end;
    finally
      EdArr.Free;
    end;
  end;

  { diagnostics.otel.headers: each masked value comes back from the header
    of the same name; a masked header the current config does not have
    clears, as an unmatched provider key does. }
  procedure RestoreOtelHeaders(Edited, Current: TJsonObject);
  var
    EdD, EdO, EdH, CurD, CurO, CurH: TJsonObject;
    Keys: TStringList;
    i: Integer;
  begin
    EdD := Edited.ChildObject('diagnostics');
    if EdD = nil then Exit;
    EdO := nil; EdH := nil; CurD := nil; CurO := nil; CurH := nil;
    try
      EdO := EdD.ChildObject('otel');
      if EdO = nil then Exit;
      EdH := EdO.ChildObject('headers');
      if EdH = nil then Exit;
      if Current <> nil then CurD := Current.ChildObject('diagnostics');
      if CurD <> nil then CurO := CurD.ChildObject('otel');
      if CurO <> nil then CurH := CurO.ChildObject('headers');
      Keys := EdH.Keys;
      try
        for i := 0 to Keys.Count - 1 do
          if IsMask(EdH.GetStr(Keys[i], '')) then
          begin
            if CurH <> nil then
              EdH.PutStr(Keys[i], CurH.GetStr(Keys[i], ''))
            else
              EdH.PutStr(Keys[i], '');
          end;
      finally
        Keys.Free;
      end;
    finally
      if CurH <> nil then CurH.Free;
      if CurO <> nil then CurO.Free;
      if CurD <> nil then CurD.Free;
      if EdH <> nil then EdH.Free;
      if EdO <> nil then EdO.Free;
      EdD.Free;
    end;
  end;

var
  Edited, Current: TJsonObject;
  EdArr, CurArr: TJsonArray;
  EdGw, CurGw: TJsonObject;
begin
  Edited := TJsonObject.Parse(EditedJSON);
  if Edited = nil then
    raise EArgumentException.Create('config body is not valid JSON');
  try
    Current := TJsonObject.Parse(CurrentJSON);
    try
      { providers[].api_key -- matched by provider name. }
      EdArr  := Edited.ChildArray('providers');
      try
        if Current <> nil then CurArr := Current.ChildArray('providers') else CurArr := nil;
        try
          RestoreArray(EdArr, CurArr, 'api_key');
        finally
          if CurArr <> nil then CurArr.Free;
        end;
      finally
        if EdArr <> nil then EdArr.Free;
      end;

      { mcp_servers[].env -- matched by server name, then per variable. }
      RestoreMCPServers(Edited, Current);

      { decision_models.backends[].api_key -- matched by backend name. }
      EdGw := Edited.ChildObject('decision_models');
      try
        if EdGw <> nil then
        begin
          EdArr := EdGw.ChildArray('backends');
          try
            CurGw := nil;
            CurArr := nil;
            if Current <> nil then CurGw := Current.ChildObject('decision_models');
            try
              if CurGw <> nil then CurArr := CurGw.ChildArray('backends');
              try
                RestoreArray(EdArr, CurArr, 'api_key');
              finally
                if CurArr <> nil then CurArr.Free;
              end;
            finally
              if CurGw <> nil then CurGw.Free;
            end;
          finally
            if EdArr <> nil then EdArr.Free;
          end;
        end;
      finally
        if EdGw <> nil then EdGw.Free;
      end;

      { gateway.token -- single object. }
      EdGw := Edited.ChildObject('gateway');
      if EdGw <> nil then
      try
        if IsMask(EdGw.GetStr('token', '')) then
        begin
          if Current <> nil then CurGw := Current.ChildObject('gateway') else CurGw := nil;
          if CurGw <> nil then
          try
            EdGw.PutStr('token', CurGw.GetStr('token', ''));
          finally
            CurGw.Free;
          end
          else
            EdGw.PutStr('token', '');
        end;
      finally
        EdGw.Free;
      end;

      { web_search.api_key -- single object. }
      EdGw := Edited.ChildObject('web_search');
      if EdGw <> nil then
      try
        if IsMask(EdGw.GetStr('api_key', '')) then
        begin
          if Current <> nil then CurGw := Current.ChildObject('web_search') else CurGw := nil;
          if CurGw <> nil then
          try
            EdGw.PutStr('api_key', CurGw.GetStr('api_key', ''));
          finally
            CurGw.Free;
          end
          else
            EdGw.PutStr('api_key', '');
        end;
      finally
        EdGw.Free;
      end;

      { tts.replicate_api_key -- single object. }
      EdGw := Edited.ChildObject('tts');
      if EdGw <> nil then
      try
        if IsMask(EdGw.GetStr('replicate_api_key', '')) then
        begin
          if Current <> nil then CurGw := Current.ChildObject('tts') else CurGw := nil;
          if CurGw <> nil then
          try
            EdGw.PutStr('replicate_api_key', CurGw.GetStr('replicate_api_key', ''));
          finally
            CurGw.Free;
          end
          else
            EdGw.PutStr('replicate_api_key', '');
        end;
        { tts.openai_api_key, the same way }
        if IsMask(EdGw.GetStr('openai_api_key', '')) then
        begin
          if Current <> nil then CurGw := Current.ChildObject('tts') else CurGw := nil;
          if CurGw <> nil then
          try
            EdGw.PutStr('openai_api_key', CurGw.GetStr('openai_api_key', ''));
          finally
            CurGw.Free;
          end
          else
            EdGw.PutStr('openai_api_key', '');
        end;
      finally
        EdGw.Free;
      end;

      { channels[].target and crons[].channel_target are masked on read
        (webhook URLs carry their token), so a save that sent them back
        untouched used to write the placeholder itself into config.json
        and break every channel. Channels are matched by name, crons by
        id -- what each list is keyed by elsewhere. }
      RestoreTopArray(Edited, Current, 'channels', 'target',         'name');
      RestoreTopArray(Edited, Current, 'crons',    'channel_target', 'id');
      RestoreOtelHeaders(Edited, Current);

      Result := Edited.ToJSON;
    finally
      if Current <> nil then Current.Free;
    end;
  finally
    Edited.Free;
  end;
end;

function FormatVersion: string;
begin
  if VersionRaw = '' then Result := VersionFallback else Result := VersionRaw;
end;

function FormatBuildInfo: string;
{$IFDEF FPC}
const
  FpcVer   = {$I %FPCVERSION%};
  FpcOS    = {$I %FPCTARGETOS%};
  FpcCPU   = {$I %FPCTARGETCPU%};
begin
  { The Windows XP build says so: "(fpc 3.2.2 Win32/i386, winxp-x86 build)". }
  if BuildFlavour <> '' then
    Result := Format('pasclaw %s (fpc %s %s/%s, %s build)',
                     [FormatVersion, FpcVer, FpcOS, FpcCPU, BuildFlavour])
  else
    Result := Format('pasclaw %s (fpc %s %s/%s)', [FormatVersion, FpcVer, FpcOS, FpcCPU]);
end;
{$ELSE}
begin
  Result := Format('pasclaw %s (delphi)', [FormatVersion]);
end;
{$ENDIF}

end.
